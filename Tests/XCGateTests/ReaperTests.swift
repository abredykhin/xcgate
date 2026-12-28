import Foundation
import Testing
@testable import XCGateCore

@Suite("Reaper and DiskCleaner")
struct ReaperTests {
    private func makeTempDir() throws -> String {
        let path = NSTemporaryDirectory() + "xcgate-reap-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func writeMockSimctl(at dir: String, stateFile: String, logFile: String) throws -> String {
        let scriptPath = (dir as NSString).appendingPathComponent("mock-simctl.sh")
        let script = """
        #!/bin/sh
        echo "$@" >> "\(logFile)"
        python3 - "\(stateFile)" "$@" <<'PY'
        import json, sys

        state_path = sys.argv[1]
        args = sys.argv[2:]

        with open(state_path, "r") as f:
            state = json.load(f)

        def save():
            with open(state_path, "w") as f:
                json.dump(state, f)

        if args[:2] == ["list", "devices"]:
            print(json.dumps({"devices": state["devices"]}))
            sys.exit(0)

        if args[0] in ("shutdown", "delete"):
            action, udid = args[0], args[1].lower()
            for rt, rows in state["devices"].items():
                for i, d in enumerate(rows):
                    if d["udid"].lower() == udid:
                        if action == "shutdown":
                            d["state"] = "Shutdown"
                        elif action == "delete":
                            rows.pop(i)
                        save()
                        sys.exit(0)
            sys.exit(0)

        sys.exit(1)
        PY
        """
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)
        return scriptPath
    }

    private func setMtime(_ path: String, date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    @Test("Ignores CoreSimulator daemon churn in data/tmp and Library/Caches when measuring activity")
    func ignoresDaemonChurnDirectories() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let udid = "AAAA-1111"
        let simRoot = (dir as NSString).appendingPathComponent("devices")
        let devDir = (simRoot as NSString).appendingPathComponent(udid)
        let tmpDir = (devDir as NSString).appendingPathComponent("data/tmp")
        let cacheDir = (devDir as NSString).appendingPathComponent("data/Library/Caches")
        let appDir = (devDir as NSString).appendingPathComponent("data/Containers/Bundle/Application")
        let plistPath = (devDir as NSString).appendingPathComponent("device.plist")

        for path in [tmpDir, cacheDir, appDir] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: plistPath, contents: Data())

        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let nowDate = Date(timeIntervalSince1970: 1_700_050_000)

        // Real activity signals are old; daemon churn directories are brand new.
        try setMtime(plistPath, date: oldDate)
        try setMtime(appDir, date: oldDate)
        try setMtime(tmpDir, date: nowDate)
        try setMtime(cacheDir, date: nowDate)

        let reaper = SimReaper(
            config: SimReaperConfig(
                simDevicesDir: simRoot,
                poolDir: (dir as NSString).appendingPathComponent("pool")
            )
        )
        let measured = reaper.activityDate(forUDID: udid)
        #expect(abs(measured.timeIntervalSince(oldDate)) < 2.0)
    }

    @Test("Spares leased and host-held simulators, stops dead-lease and idle sims on --apply")
    func reapPriorityAndDryRunVsApply() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let simRoot = (dir as NSString).appendingPathComponent("devices")
        let poolDir = (dir as NSString).appendingPathComponent("pool")
        let stateFile = (dir as NSString).appendingPathComponent("state.json")
        let logFile = (dir as NSString).appendingPathComponent("simctl.log")

        let leasedUDID = "1111-LEASED"
        let hostHeldUDID = "2222-HOST"
        let deadLeaseUDID = "3333-DEAD"
        let idlePoolUDID = "4444-IDLE-POOL"

        let now = Date()
        let oldTime = now.addingTimeInterval(-3600)

        for udid in [leasedUDID, hostHeldUDID, deadLeaseUDID, idlePoolUDID] {
            let devDir = (simRoot as NSString).appendingPathComponent(udid)
            try FileManager.default.createDirectory(atPath: devDir, withIntermediateDirectories: true)
            let plist = (devDir as NSString).appendingPathComponent("device.plist")
            FileManager.default.createFile(atPath: plist, contents: Data())
            try setMtime(plist, date: oldTime)
        }

        let state = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
              {"udid": "\(leasedUDID)", "name": "xcgate Pool iPhone 0", "state": "Booted", "isAvailable": true},
              {"udid": "\(hostHeldUDID)", "name": "iPhone 17 Pro", "state": "Booted", "isAvailable": true},
              {"udid": "\(deadLeaseUDID)", "name": "xcgate Pool iPhone 1", "state": "Booted", "isAvailable": true},
              {"udid": "\(idlePoolUDID)", "name": "xcgate Pool iPhone 2", "state": "Booted", "isAvailable": true}
            ]
          }
        }
        """
        try state.write(toFile: stateFile, atomically: true, encoding: .utf8)
        let mockSimctl = try writeMockSimctl(at: dir, stateFile: stateFile, logFile: logFile)

        let pool = SimLeasePool(config: SimLeaseConfig(poolDir: poolDir, simctlPath: mockSimctl))
        try pool.ensureDirectories()

        // Hold an active kernel lock for leasedUDID.
        let activeLock = try FileLock.tryAcquire(path: pool.udidLockPath(leasedUDID))
        defer { activeLock?.release() }

        // Leave a dead lease JSON (no flock held) for deadLeaseUDID.
        FileManager.default.createFile(atPath: pool.leaseMetadataPath(deadLeaseUDID), contents: Data("{}".utf8))

        // Dry run first: nothing should be shut down.
        let dryReaper = SimReaper(
            config: SimReaperConfig(
                simDevicesDir: simRoot,
                poolDir: poolDir,
                idleMinutes: 30,
                poolIdleMinutes: 5,
                apply: false,
                simctlPath: mockSimctl
            )
        )
        let dryReport = dryReaper.reap(
            now: now,
            hostProcessCommands: ["xcodebuild test -destination id=\(hostHeldUDID)"],
            simulatorGUIOpen: false
        )
        #expect(dryReport.stoppedCount == 0)
        #expect(dryReport.actions.first(where: { $0.udid == leasedUDID })?.decision == .spare)
        #expect(dryReport.actions.first(where: { $0.udid == hostHeldUDID })?.decision == .spare)
        #expect(dryReport.actions.first(where: { $0.udid == deadLeaseUDID })?.decision == .stop)
        #expect(dryReport.actions.first(where: { $0.udid == idlePoolUDID })?.decision == .stop)

        // Apply run: stops dead-lease and idle pool sim, cleans up dead lease JSON.
        let applyReaper = SimReaper(
            config: SimReaperConfig(
                simDevicesDir: simRoot,
                poolDir: poolDir,
                idleMinutes: 30,
                poolIdleMinutes: 5,
                apply: true,
                simctlPath: mockSimctl
            )
        )
        let applyReport = applyReaper.reap(
            now: now,
            hostProcessCommands: ["xcodebuild test -destination id=\(hostHeldUDID)"],
            simulatorGUIOpen: false
        )
        #expect(applyReport.stoppedCount == 2)
        #expect(!FileManager.default.fileExists(atPath: pool.leaseMetadataPath(deadLeaseUDID)))

        let log = try String(contentsOfFile: logFile, encoding: .utf8)
        #expect(log.contains("shutdown \(deadLeaseUDID)"))
        #expect(log.contains("shutdown \(idlePoolUDID)"))
        #expect(!log.contains("shutdown \(leasedUDID)"))
        #expect(!log.contains("shutdown \(hostHeldUDID)"))
    }

    @Test("DiskCleaner removes stale DerivedData and dead ephemeral simulators on --apply while sparing active ones")
    func diskCleanerReclaimsStaleArtifacts() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let ddDir = (dir as NSString).appendingPathComponent("DerivedData")
        let simDir = (dir as NSString).appendingPathComponent("Devices")
        let poolDir = (dir as NSString).appendingPathComponent("pool")
        let stateFile = (dir as NSString).appendingPathComponent("state.json")
        let logFile = (dir as NSString).appendingPathComponent("simctl.log")

        let staleDD = (ddDir as NSString).appendingPathComponent("OldApp-abc")
        let freshDD = (ddDir as NSString).appendingPathComponent("ActiveApp-xyz")
        for path in [staleDD, freshDD, simDir] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(
            atPath: (staleDD as NSString).appendingPathComponent("build.bin"),
            contents: Data(repeating: 0xAA, count: 4096)
        )

        let now = Date()
        try setMtime(staleDD, date: now.addingTimeInterval(-3 * 86_400))
        try setMtime(freshDD, date: now.addingTimeInterval(-60))

        let deadEphemeralUDID = "EPHEM-DEAD-1"
        let bootedUDID = "BOOTED-SIM-1"
        let state = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
              {"udid": "\(deadEphemeralUDID)", "name": "xcgate ephemeral 999999", "state": "Shutdown", "isAvailable": true},
              {"udid": "\(bootedUDID)", "name": "xcgate Pool iPhone 0", "state": "Booted", "isAvailable": true}
            ]
          }
        }
        """
        try state.write(toFile: stateFile, atomically: true, encoding: .utf8)
        let mockSimctl = try writeMockSimctl(at: dir, stateFile: stateFile, logFile: logFile)

        // Dry run keeps everything intact.
        let dryCleaner = DiskCleaner(
            config: DiskCleanerConfig(
                derivedDataDir: ddDir,
                simDevicesDir: simDir,
                poolDir: poolDir,
                derivedDataAgeDays: 1,
                simAgeDays: 7,
                activeMinutes: 60,
                apply: false,
                simctlPath: mockSimctl
            )
        )
        let dryReport = dryCleaner.clean(now: now, isProcessAlive: { _ in false })
        #expect(dryReport.candidates.count == 2)
        #expect(FileManager.default.fileExists(atPath: staleDD))

        // Apply removes stale DerivedData and deletes the dead ephemeral simulator, sparing freshDD and bootedUDID.
        let applyCleaner = DiskCleaner(
            config: DiskCleanerConfig(
                derivedDataDir: ddDir,
                simDevicesDir: simDir,
                poolDir: poolDir,
                derivedDataAgeDays: 1,
                simAgeDays: 7,
                activeMinutes: 60,
                apply: true,
                simctlPath: mockSimctl
            )
        )
        let applyReport = applyCleaner.clean(now: now, isProcessAlive: { _ in false })
        #expect(applyReport.candidates.count == 2)
        #expect(!FileManager.default.fileExists(atPath: staleDD))
        #expect(FileManager.default.fileExists(atPath: freshDD))

        let log = try String(contentsOfFile: logFile, encoding: .utf8)
        #expect(log.contains("delete \(deadEphemeralUDID)"))
        #expect(!log.contains("delete \(bootedUDID)"))
    }
}
