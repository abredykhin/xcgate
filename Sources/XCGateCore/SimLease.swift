import Foundation

public struct SimctlDevice: Sendable, Equatable, Codable {
    public let udid: String
    public let name: String
    public let state: String
    public let isAvailable: Bool?
    public let deviceTypeIdentifier: String?

    public init(
        udid: String,
        name: String,
        state: String,
        isAvailable: Bool? = true,
        deviceTypeIdentifier: String? = nil
    ) {
        self.udid = udid
        self.name = name
        self.state = state
        self.isAvailable = isAvailable
        self.deviceTypeIdentifier = deviceTypeIdentifier
    }

    public var available: Bool {
        isAvailable ?? true
    }

    public var isBooted: Bool {
        state == "Booted"
    }
}

public struct SimctlDeviceType: Sendable, Equatable, Codable {
    public let name: String
    public let identifier: String
    public let productFamily: String?

    public init(name: String, identifier: String, productFamily: String? = nil) {
        self.name = name
        self.identifier = identifier
        self.productFamily = productFamily
    }
}

public struct SimctlRuntime: Sendable, Equatable, Codable {
    public let identifier: String
    public let version: String
    public let isAvailable: Bool?
    public let platform: String?
    public let supportedDeviceTypes: [SimctlDeviceType]?

    public init(
        identifier: String,
        version: String,
        isAvailable: Bool? = true,
        platform: String? = "iOS",
        supportedDeviceTypes: [SimctlDeviceType]? = []
    ) {
        self.identifier = identifier
        self.version = version
        self.isAvailable = isAvailable
        self.platform = platform
        self.supportedDeviceTypes = supportedDeviceTypes
    }

    public var available: Bool {
        isAvailable ?? false
    }

    public var isIOS: Bool {
        platform == "iOS" || identifier.contains(".iOS-")
    }
}

private struct SimctlDevicesResponse: Decodable {
    let devices: [String: [SimctlDevice]]
}

private struct SimctlRuntimesResponse: Decodable {
    let runtimes: [SimctlRuntime]
}

public struct SimctlClient: Sendable {
    public let customBinaryPath: String?

    public init(customBinaryPath: String? = nil) {
        self.customBinaryPath = customBinaryPath?.isEmpty == true ? nil : customBinaryPath
    }

    public func run(_ arguments: [String]) -> ProcessResult {
        if let customBinaryPath {
            return ProcessRunner.run(executable: customBinaryPath, arguments: arguments)
        }
        return ProcessRunner.run(executable: "/usr/bin/xcrun", arguments: ["simctl"] + arguments)
    }

    public func listDevices(availableOnly: Bool = false) -> [String: [SimctlDevice]] {
        let args = availableOnly ? ["list", "devices", "available", "-j"] : ["list", "devices", "-j"]
        let res = run(args)
        guard res.exitCode == 0, let data = res.stdout.data(using: .utf8) else {
            return [:]
        }
        return (try? JSONDecoder().decode(SimctlDevicesResponse.self, from: data).devices) ?? [:]
    }

    public func listRuntimes() -> [SimctlRuntime] {
        let res = run(["list", "runtimes", "-j"])
        guard res.exitCode == 0, let data = res.stdout.data(using: .utf8) else {
            return []
        }
        return (try? JSONDecoder().decode(SimctlRuntimesResponse.self, from: data).runtimes) ?? []
    }

    public func bootedDevices() -> [SimctlDevice] {
        listDevices().values
            .flatMap { $0 }
            .filter(\.isBooted)
    }

    public func isBooted(udid: String) -> Bool {
        let target = udid.lowercased()
        return bootedDevices().contains { $0.udid.lowercased() == target }
    }

    public func create(
        name: String,
        deviceTypeIdentifier: String,
        runtimeIdentifier: String
    ) -> String? {
        let res = run(["create", name, deviceTypeIdentifier, runtimeIdentifier])
        guard res.exitCode == 0 else { return nil }
        let udid = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return udid.isEmpty ? nil : udid
    }

    @discardableResult
    public func delete(udid: String) -> Bool {
        run(["delete", udid]).exitCode == 0
    }

    @discardableResult
    public func boot(udid: String) -> Bool {
        run(["boot", udid]).exitCode == 0
    }

    @discardableResult
    public func bootStatus(udid: String) -> Bool {
        run(["bootstatus", udid, "-b"]).exitCode == 0
    }

    @discardableResult
    public func shutdown(udid: String) -> Bool {
        run(["shutdown", udid]).exitCode == 0
    }

    @discardableResult
    public func erase(udid: String) -> Bool {
        run(["erase", udid]).exitCode == 0
    }
}

public enum DeviceResolutionPlan: Sendable, Equatable {
    case reuse(udid: String, name: String)
    case create(
        name: String,
        deviceTypeIdentifier: String,
        runtimeIdentifier: String,
        staleUnavailableUDIDs: [String]
    )
}

public enum DeviceSelector {
    public static let poolNamePrefix = "xcgate Pool "
    private static let preferredPhoneNames = ["iPhone 18 Pro", "iPhone 17 Pro", "iPhone 16 Pro"]

    /// Selects a deterministic pool simulator while avoiding foldable/unexpected defaults
    /// (such as iPhone Duo / Fold variants) unless explicitly requested via `--type`.
    public static func plan(
        slot: Int,
        requestedType: String?,
        requestedName: String?,
        devicesByRuntime: [String: [SimctlDevice]],
        runtimes: [SimctlRuntime]
    ) -> DeviceResolutionPlan? {
        let iosRuntimes = runtimes
            .filter { $0.available && $0.isIOS }
            .sorted { compareVersions($0.version, $1.version) == .orderedDescending }

        var chosenRuntime: SimctlRuntime?
        var chosenDeviceType: SimctlDeviceType?

        if let requestedType, !requestedType.isEmpty {
            outer: for runtime in iosRuntimes {
                for dt in runtime.supportedDeviceTypes ?? [] {
                    if dt.name == requestedType || dt.identifier == requestedType {
                        chosenRuntime = runtime
                        chosenDeviceType = dt
                        break outer
                    }
                }
            }
        } else {
            outerPreferred: for preferred in preferredPhoneNames {
                for runtime in iosRuntimes {
                    for dt in runtime.supportedDeviceTypes ?? [] where dt.name == preferred {
                        chosenRuntime = runtime
                        chosenDeviceType = dt
                        break outerPreferred
                    }
                }
            }

            if chosenRuntime == nil {
                for runtime in iosRuntimes {
                    let candidates = (runtime.supportedDeviceTypes ?? []).filter { dt in
                        dt.productFamily == "iPhone"
                            && !dt.name.localizedCaseInsensitiveContains("Duo")
                            && !dt.name.localizedCaseInsensitiveContains("Fold")
                    }
                    if let first = candidates.first {
                        chosenRuntime = runtime
                        chosenDeviceType = first
                        break
                    }
                }
            }

            if chosenRuntime == nil {
                for runtime in iosRuntimes {
                    if let first = (runtime.supportedDeviceTypes ?? []).first(where: { $0.productFamily == "iPhone" }) {
                        chosenRuntime = runtime
                        chosenDeviceType = first
                        break
                    }
                }
            }
        }

        guard let runtime = chosenRuntime, let deviceType = chosenDeviceType else {
            return nil
        }

        let simName: String
        if let requestedName, !requestedName.isEmpty {
            simName = requestedName
        } else if let requestedType, !requestedType.isEmpty {
            simName = "\(poolNamePrefix)\(deviceType.name) \(slot)"
        } else {
            simName = "\(poolNamePrefix)iPhone \(slot)"
        }

        var matches: [(matchesPreferredRuntime: Bool, runtimeID: String, udid: String)] = []
        var staleUnavailable: [String] = []

        for (runtimeID, devices) in devicesByRuntime {
            for device in devices where device.name == simName {
                if !device.available {
                    if device.state == "Shutdown" {
                        staleUnavailable.append(device.udid)
                    }
                    continue
                }
                if requestedName != nil || device.deviceTypeIdentifier == deviceType.identifier {
                    matches.append((runtimeID == runtime.identifier, runtimeID, device.udid))
                }
            }
        }

        if !matches.isEmpty {
            matches.sort { lhs, rhs in
                if lhs.matchesPreferredRuntime != rhs.matchesPreferredRuntime {
                    return lhs.matchesPreferredRuntime
                }
                if lhs.runtimeID != rhs.runtimeID {
                    return lhs.runtimeID > rhs.runtimeID
                }
                return lhs.udid < rhs.udid
            }
            return .reuse(udid: matches[0].udid, name: simName)
        }

        return .create(
            name: simName,
            deviceTypeIdentifier: deviceType.identifier,
            runtimeIdentifier: runtime.identifier,
            staleUnavailableUDIDs: staleUnavailable.sorted()
        )
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lParts = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let rParts = rhs.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(lParts.count, rParts.count)
        for i in 0..<count {
            let l = i < lParts.count ? lParts[i] : 0
            let r = i < rParts.count ? rParts[i] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }
}

public struct SimLeaseConfig: Sendable, Equatable {
    public var poolDir: String
    public var slots: Int
    public var timeoutSeconds: TimeInterval
    public var pollInterval: TimeInterval
    public var simctlPath: String?
    public var memoryConfig: MemoryGateConfig

    public init(
        poolDir: String = "/tmp/xcgate/sim-pool",
        slots: Int = 2,
        timeoutSeconds: TimeInterval = 900,
        pollInterval: TimeInterval = 0.2,
        simctlPath: String? = nil,
        memoryConfig: MemoryGateConfig = MemoryGateConfig()
    ) {
        self.poolDir = poolDir
        self.slots = max(1, slots)
        self.timeoutSeconds = max(0, timeoutSeconds)
        self.pollInterval = max(0.01, pollInterval)
        self.simctlPath = simctlPath
        self.memoryConfig = memoryConfig
    }

    public static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment
    ) -> SimLeaseConfig {
        let stateDir = env["XCGATE_STATE_DIR"] ?? "/tmp/xcgate"
        let poolDir = env["XCGATE_SIM_POOL_DIR"]
            ?? (stateDir as NSString).appendingPathComponent("sim-pool")
        let slots = env["XCGATE_SIM_SLOTS"].flatMap(Int.init).map { max(1, $0) } ?? 2
        let timeout = env["XCGATE_SIM_TIMEOUT_SECONDS"].flatMap(TimeInterval.init) ?? 900
        let simctl = env["XCGATE_SIMCTL_BIN"]
        return SimLeaseConfig(
            poolDir: poolDir,
            slots: slots,
            timeoutSeconds: timeout,
            simctlPath: simctl,
            memoryConfig: MemoryGateConfig.fromEnvironment(env)
        )
    }
}

public struct SimRunOptions: Sendable, Equatable {
    public var requestedType: String?
    public var requestedName: String?
    public var requestedUDID: String?
    public var clean: Bool
    public var boot: Bool
    public var keepBooted: Bool
    public var forceShutdown: Bool
    public var timeoutOverride: TimeInterval?
    public var command: [String]

    public init(
        requestedType: String? = nil,
        requestedName: String? = nil,
        requestedUDID: String? = nil,
        clean: Bool = false,
        boot: Bool = true,
        keepBooted: Bool = false,
        forceShutdown: Bool = false,
        timeoutOverride: TimeInterval? = nil,
        command: [String]
    ) {
        self.requestedType = requestedType
        self.requestedName = requestedName
        self.requestedUDID = requestedUDID
        self.clean = clean
        self.boot = boot
        self.keepBooted = keepBooted
        self.forceShutdown = forceShutdown
        self.timeoutOverride = timeoutOverride
        self.command = command
    }
}

public struct SimLeaseMetadata: Sendable, Equatable, Codable {
    public let pid: Int32
    public let slot: Int
    public let udid: String
    public let startedAt: String
    public let cwd: String
    public let command: String

    public init(
        pid: Int32,
        slot: Int,
        udid: String,
        startedAt: String,
        cwd: String,
        command: String
    ) {
        self.pid = pid
        self.slot = slot
        self.udid = udid
        self.startedAt = startedAt
        self.cwd = cwd
        self.command = command
    }
}

public struct SimPoolStatus: Sendable, Equatable {
    public let poolDir: String
    public let totalSlots: Int
    public let activeLeases: [SimLeaseMetadata]
    public let waitingTickets: [QueueTicket]
    public let bootedDevices: [SimctlDevice]

    public func formattedText() -> String {
        var lines: [String] = [
            "=== Simulator pool (\(poolDir), slots=\(totalSlots)) ===",
        ]
        if activeLeases.isEmpty {
            lines.append("  (no active leases)")
        } else {
            for lease in activeLeases {
                lines.append("  ACTIVE  slot-\(lease.slot)  \(lease.udid)  pid=\(lease.pid)  cmd=\(lease.command)")
            }
        }
        if !waitingTickets.isEmpty {
            lines.append("  Waiting queue (\(waitingTickets.count)):")
            for ticket in waitingTickets {
                lines.append("    WAIT  pid \(ticket.pid) (\(ticket.filename))")
            }
        }
        lines.append("=== Booted iOS simulators ===")
        if bootedDevices.isEmpty {
            lines.append("  (none)")
        } else {
            for dev in bootedDevices {
                lines.append("  \(dev.name) (\(dev.udid))")
            }
        }
        return lines.joined(separator: "\n")
    }
}

public struct SimLeasePool: Sendable {
    public let config: SimLeaseConfig
    public let environment: [String: String]
    public let simctl: SimctlClient

    public init(
        config: SimLeaseConfig = SimLeaseConfig.fromEnvironment(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.config = config
        self.environment = environment
        self.simctl = SimctlClient(customBinaryPath: config.simctlPath)
    }

    public var queueDir: String { (config.poolDir as NSString).appendingPathComponent("queue") }
    public var leasesDir: String { (config.poolDir as NSString).appendingPathComponent("leases") }
    public var releasedDir: String { (config.poolDir as NSString).appendingPathComponent("released") }
    public var createLockPath: String { (config.poolDir as NSString).appendingPathComponent("create.lock") }

    public func slotLockPath(_ slot: Int) -> String {
        (config.poolDir as NSString).appendingPathComponent("slot-\(slot).lock")
    }

    public func udidLockPath(_ udid: String) -> String {
        (config.poolDir as NSString).appendingPathComponent("udid-\(udid.lowercased()).lock")
    }

    public func leaseMetadataPath(_ udid: String) -> String {
        (leasesDir as NSString).appendingPathComponent("\(udid.lowercased()).json")
    }

    public func releasedMarkerPath(_ udid: String) -> String {
        (releasedDir as NSString).appendingPathComponent(udid.lowercased())
    }

    public func ensureDirectories() throws {
        for dir in [config.poolDir, queueDir, leasesDir, releasedDir] {
            try FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: nil
            )
        }
    }

    public func isLeased(udid: String) -> Bool {
        LockInspector.isLocked(atPath: udidLockPath(udid))
    }

    public func status() -> SimPoolStatus {
        try? ensureDirectories()
        var active: [SimLeaseMetadata] = []
        if let files = try? FileManager.default.contentsOfDirectory(atPath: leasesDir) {
            for file in files.sorted() where file.hasSuffix(".json") {
                let udid = String(file.dropLast(5))
                let fullPath = (leasesDir as NSString).appendingPathComponent(file)
                if isLeased(udid: udid),
                   let data = FileManager.default.contents(atPath: fullPath),
                   let meta = try? JSONDecoder().decode(SimLeaseMetadata.self, from: data)
                {
                    active.append(meta)
                } else {
                    try? FileManager.default.removeItem(atPath: fullPath)
                }
            }
        }

        let queue = FIFOQueue(directory: queueDir)
        return SimPoolStatus(
            poolDir: config.poolDir,
            totalSlots: config.slots,
            activeLeases: active,
            waitingTickets: queue.liveTickets(),
            bootedDevices: simctl.bootedDevices()
        )
    }

    /// Acquires an exclusive pool slot + per-UDID kernel lock, optionally cleans and boots the
    /// simulator, runs `options.command` with `SIM_ID` and `SIM_SLOT` exported, and shuts the
    /// simulator down on exit.
    public func run(
        options: SimRunOptions,
        onMessage: (@Sendable (String) -> Void)? = nil
    ) -> Int32 {
        let log: @Sendable (String) -> Void = onMessage ?? { msg in
            fputs("\(msg)\n", stderr)
        }

        guard let executable = options.command.first else {
            log("xcgate sim: missing command after --")
            return 64
        }

        do {
            try ensureDirectories()
        } catch {
            log("xcgate sim: failed to prepare pool directories: \(error.localizedDescription)")
            return 75
        }

        let timeout = options.timeoutOverride ?? config.timeoutSeconds
        let queue = FIFOQueue(directory: queueDir)
        let ticket: QueueTicket
        do {
            ticket = try queue.enqueue()
        } catch {
            log("xcgate sim: failed to join queue: \(error.localizedDescription)")
            return 75
        }

        var ticketRemoved = false
        func dropTicketOnce() {
            if !ticketRemoved {
                ticketRemoved = true
                queue.remove(ticket)
            }
        }
        defer { dropTicketOnce() }

        let deadline = Date().addingTimeInterval(timeout)
        var announcedWait = false

        var acquiredSlotLock: FileLock?
        var acquiredSlotIndex = 0
        var acquiredUDIDLock: FileLock?
        var acquiredUDID = ""

        while true {
            if queue.headTicket() == ticket {
                let requestedUDIDBusy = options.requestedUDID.map { isLeased(udid: $0) } ?? false
                if !requestedUDIDBusy {
                    var foundBoth = false
                    for slotIndex in 0..<config.slots {
                        guard let slotLock = try? FileLock.tryAcquire(path: slotLockPath(slotIndex)) else {
                            continue
                        }

                        guard let resolvedUDID = resolveOrCreateSimulator(
                            slot: slotIndex,
                            options: options,
                            log: log
                        ) else {
                            slotLock.release()
                            return 1
                        }

                        if let udidLock = try? FileLock.tryAcquire(path: udidLockPath(resolvedUDID)) {
                            acquiredSlotLock = slotLock
                            acquiredSlotIndex = slotIndex
                            acquiredUDIDLock = udidLock
                            acquiredUDID = resolvedUDID
                            foundBoth = true
                            break
                        } else {
                            slotLock.release()
                        }
                    }

                    if foundBoth {
                        break
                    }
                }
            }

            if !announcedWait {
                announcedWait = true
                log("xcgate sim: waiting for simulator pool slot (slots=\(config.slots), timeout \(Int(timeout))s)")
            }

            if Date() >= deadline {
                log("xcgate sim: timed out waiting for a simulator slot after \(Int(timeout))s")
                return 75
            }

            Thread.sleep(forTimeInterval: min(config.pollInterval, max(0.01, deadline.timeIntervalSinceNow)))
        }

        // Release FIFO head immediately so the next waiter can claim another free slot.
        dropTicketOnce()

        guard let slotLock = acquiredSlotLock, let udidLock = acquiredUDIDLock else {
            return 75
        }
        defer {
            udidLock.release()
            slotLock.release()
        }

        let wasBootedBefore = simctl.isBooted(udid: acquiredUDID)

        // Check memory pressure and device budget before allocating simulator RAM.
        if !config.memoryConfig.bypass {
            var evalEnv = environment
            if let customSimctl = config.simctlPath {
                evalEnv["XCGATE_SIMCTL_BIN"] = customSimctl
            }
            var snapshot = MemoryPressureMonitor.readSnapshot(targetUDID: acquiredUDID, environment: evalEnv)
            if wasBootedBefore && !snapshot.targetAlreadyBooted {
                snapshot = MemorySnapshot(
                    pressureLevel: snapshot.pressureLevel,
                    swapUsedMB: snapshot.swapUsedMB,
                    reclaimableMB: snapshot.reclaimableMB,
                    bootedSimulators: snapshot.bootedSimulators,
                    runningEmulators: snapshot.runningEmulators,
                    targetAlreadyBooted: true
                )
            }
            let decision = MemoryPressureEvaluator.evaluate(
                snapshot: snapshot,
                config: config.memoryConfig,
                kind: .sim
            )
            switch decision {
            case .allow:
                break
            case .warn(let msg):
                log("xcgate sim: \(msg)")
            case .deny(let msg):
                log("xcgate sim: \(msg)")
                return decision.exitCode
            }
        }

        writeLeaseMetadata(
            slot: acquiredSlotIndex,
            udid: acquiredUDID,
            command: options.command.joined(separator: " ")
        )

        defer {
            let shouldShutdown: Bool
            if options.keepBooted {
                shouldShutdown = false
            } else if options.requestedUDID != nil && wasBootedBefore && !options.forceShutdown {
                shouldShutdown = false
            } else {
                shouldShutdown = true
            }

            if shouldShutdown {
                simctl.shutdown(udid: acquiredUDID)
            }
            touchReleasedMarker(udid: acquiredUDID)
            try? FileManager.default.removeItem(atPath: leaseMetadataPath(acquiredUDID))
        }

        if options.clean {
            simctl.shutdown(udid: acquiredUDID)
            if !simctl.erase(udid: acquiredUDID) {
                log("xcgate sim: failed to erase simulator \(acquiredUDID)")
                return 1
            }
        }

        if options.boot {
            if !simctl.isBooted(udid: acquiredUDID) {
                _ = simctl.boot(udid: acquiredUDID)
            }
            if !simctl.bootStatus(udid: acquiredUDID) {
                log("xcgate sim: simulator \(acquiredUDID) failed to boot")
                return 1
            }
        }

        var childEnv = environment
        childEnv["SIM_ID"] = acquiredUDID
        childEnv["SIM_SLOT"] = String(acquiredSlotIndex)

        let resolvedExec = resolveExecutablePath(executable, env: childEnv)
        return ProcessRunner.runInherited(
            executable: resolvedExec,
            arguments: Array(options.command.dropFirst()),
            environment: childEnv
        )
    }

    private func resolveOrCreateSimulator(
        slot: Int,
        options: SimRunOptions,
        log: (String) -> Void
    ) -> String? {
        if let reqUDID = options.requestedUDID, !reqUDID.isEmpty {
            let target = reqUDID.lowercased()
            let available = simctl.listDevices(availableOnly: true).values.flatMap { $0 }
            if let match = available.first(where: { $0.udid.lowercased() == target && $0.available }) {
                return match.udid
            }
            log("xcgate sim: not an available simulator UDID: \(reqUDID)")
            return nil
        }

        guard let createLock = try? FileLock.acquire(path: createLockPath, timeout: 60) else {
            log("xcgate sim: timed out waiting for simulator creation lock")
            return nil
        }
        defer { createLock.release() }

        let devices = simctl.listDevices()
        let runtimes = simctl.listRuntimes()
        guard let plan = DeviceSelector.plan(
            slot: slot,
            requestedType: options.requestedType,
            requestedName: options.requestedName,
            devicesByRuntime: devices,
            runtimes: runtimes
        ) else {
            log("xcgate sim: no available iOS runtime supports device type \(options.requestedType ?? "iPhone")")
            return nil
        }

        switch plan {
        case .reuse(let udid, _):
            return udid
        case .create(let name, let dtID, let rtID, let staleUDIDs):
            for stale in staleUDIDs {
                simctl.delete(udid: stale)
            }
            guard let created = simctl.create(
                name: name,
                deviceTypeIdentifier: dtID,
                runtimeIdentifier: rtID
            ) else {
                log("xcgate sim: failed to create simulator '\(name)'")
                return nil
            }
            return created
        }
    }

    private func writeLeaseMetadata(slot: Int, udid: String, command: String) {
        let formatter = ISO8601DateFormatter()
        let meta = SimLeaseMetadata(
            pid: getpid(),
            slot: slot,
            udid: udid,
            startedAt: formatter.string(from: Date()),
            cwd: FileManager.default.currentDirectoryPath,
            command: command
        )
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: URL(fileURLWithPath: leaseMetadataPath(udid)), options: .atomic)
        }
    }

    private func touchReleasedMarker(udid: String) {
        let path = releasedMarkerPath(udid)
        if FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
        } else {
            FileManager.default.createFile(atPath: path, contents: Data())
        }
    }

    private func resolveExecutablePath(_ executable: String, env: [String: String]) -> String {
        if executable.contains("/") {
            return executable
        }
        let pathEnv = env["PATH"] ?? "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        for dir in pathEnv.split(separator: ":") {
            let candidate = (String(dir) as NSString).appendingPathComponent(executable)
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return executable
    }
}
