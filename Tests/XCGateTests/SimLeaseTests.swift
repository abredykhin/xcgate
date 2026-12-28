import Foundation
import Testing
@testable import XCGateCore

@Suite("SimLease and DeviceSelector")
struct SimLeaseTests {
    private func makeTempDir() throws -> String {
        let path = NSTemporaryDirectory() + "xcgate-sim-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func writeMockSimctl(at dir: String, stateFile: String, logFile: String) throws -> String {
        let scriptPath = (dir as NSString).appendingPathComponent("mock-simctl.sh")
        let script = """
        #!/bin/sh
        echo "$@" >> "\(logFile)"
        python3 - "\(stateFile)" "$@" <<'PY'
        import json, sys, uuid

        state_path = sys.argv[1]
        args = sys.argv[2:]

        with open(state_path, "r") as f:
            state = json.load(f)

        def save():
            with open(state_path, "w") as f:
                json.dump(state, f)

        if args[:2] == ["list", "devices"]:
            if "-j" in args:
                print(json.dumps({"devices": state["devices"]}))
            else:
                for rt, rows in state["devices"].items():
                    for d in rows:
                        print(f"    {d['name']} ({d['udid']}) ({d['state']})")
            sys.exit(0)

        if args[:2] == ["list", "runtimes"]:
            print(json.dumps({"runtimes": state["runtimes"]}))
            sys.exit(0)

        if args[0] == "create":
            name, dt, rt = args[1], args[2], args[3]
            new_udid = str(uuid.uuid4()).upper()
            state["devices"].setdefault(rt, []).append({
                "udid": new_udid,
                "name": name,
                "state": "Shutdown",
                "isAvailable": True,
                "deviceTypeIdentifier": dt
            })
            save()
            print(new_udid)
            sys.exit(0)

        if args[0] in ("boot", "shutdown", "erase", "delete"):
            action, udid = args[0], args[1].lower()
            for rt, rows in state["devices"].items():
                for i, d in enumerate(rows):
                    if d["udid"].lower() == udid:
                        if action == "boot":
                            d["state"] = "Booted"
                        elif action == "shutdown":
                            d["state"] = "Shutdown"
                        elif action == "delete":
                            rows.pop(i)
                        save()
                        sys.exit(0)
            sys.exit(0)

        if args[0] == "bootstatus":
            sys.exit(0)

        sys.exit(1)
        PY
        """
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)
        return scriptPath
    }

    private func writeInitialSimState(at path: String) throws {
        let state = """
        {
          "runtimes": [
            {
              "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-18-5",
              "version": "18.5",
              "isAvailable": true,
              "platform": "iOS",
              "supportedDeviceTypes": [
                {
                  "name": "iPhone Duo",
                  "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo",
                  "productFamily": "iPhone"
                },
                {
                  "name": "iPhone 17 Pro",
                  "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
                  "productFamily": "iPhone"
                }
              ]
            }
          ],
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
              {
                "udid": "11111111-1111-1111-1111-111111111111",
                "name": "xcgate Pool iPhone 0",
                "state": "Shutdown",
                "isAvailable": true,
                "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
              },
              {
                "udid": "22222222-2222-2222-2222-222222222222",
                "name": "xcgate Pool iPhone 1",
                "state": "Shutdown",
                "isAvailable": true,
                "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
              }
            ]
          }
        }
        """
        try state.write(toFile: path, atomically: true, encoding: .utf8)
    }

    @Test("DeviceSelector skips foldable Duo defaults and picks standard iPhone")
    func skipsFoldableDefault() {
        let runtimes = [
            SimctlRuntime(
                identifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-1",
                version: "27.1",
                isAvailable: true,
                platform: "iOS",
                supportedDeviceTypes: [
                    SimctlDeviceType(name: "iPhone Duo", identifier: "dt.duo", productFamily: "iPhone"),
                    SimctlDeviceType(name: "iPhone Air", identifier: "dt.air", productFamily: "iPhone"),
                ]
            ),
        ]
        let plan = DeviceSelector.plan(
            slot: 0,
            requestedType: nil,
            requestedName: nil,
            devicesByRuntime: [:],
            runtimes: runtimes
        )
        #expect(
            plan == .create(
                name: "xcgate Pool iPhone 0",
                deviceTypeIdentifier: "dt.air",
                runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-1",
                staleUnavailableUDIDs: []
            )
        )
    }

    @Test("DeviceSelector reuses existing pool simulator and respects requested --type")
    func reusesExistingAndRespectsType() {
        let rtID = "com.apple.CoreSimulator.SimRuntime.iOS-18-5"
        let runtimes = [
            SimctlRuntime(
                identifier: rtID,
                version: "18.5",
                isAvailable: true,
                platform: "iOS",
                supportedDeviceTypes: [
                    SimctlDeviceType(name: "iPhone 17 Pro", identifier: "dt.17pro", productFamily: "iPhone"),
                    SimctlDeviceType(name: "iPad Pro 13-inch", identifier: "dt.ipad13", productFamily: "iPad"),
                ]
            ),
        ]
        let devices: [String: [SimctlDevice]] = [
            rtID: [
                SimctlDevice(
                    udid: "AAAA-0000",
                    name: "xcgate Pool iPhone 0",
                    state: "Shutdown",
                    isAvailable: true,
                    deviceTypeIdentifier: "dt.17pro"
                ),
            ],
        ]

        let reused = DeviceSelector.plan(
            slot: 0,
            requestedType: nil,
            requestedName: nil,
            devicesByRuntime: devices,
            runtimes: runtimes
        )
        #expect(reused == .reuse(udid: "AAAA-0000", name: "xcgate Pool iPhone 0"))

        let ipad = DeviceSelector.plan(
            slot: 1,
            requestedType: "iPad Pro 13-inch",
            requestedName: nil,
            devicesByRuntime: devices,
            runtimes: runtimes
        )
        #expect(
            ipad == .create(
                name: "xcgate Pool iPad Pro 13-inch 1",
                deviceTypeIdentifier: "dt.ipad13",
                runtimeIdentifier: rtID,
                staleUnavailableUDIDs: []
            )
        )
    }

    @Test("Leases simulator, exports SIM_ID and SIM_SLOT, boots, and shuts down on exit")
    func leaseLifecycleWithMockSimctl() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let stateFile = (dir as NSString).appendingPathComponent("state.json")
        let simLog = (dir as NSString).appendingPathComponent("simctl.log")
        let outputFile = (dir as NSString).appendingPathComponent("child.out")
        try writeInitialSimState(at: stateFile)
        let mockSimctl = try writeMockSimctl(at: dir, stateFile: stateFile, logFile: simLog)

        let config = SimLeaseConfig(
            poolDir: (dir as NSString).appendingPathComponent("pool"),
            slots: 2,
            timeoutSeconds: 10,
            pollInterval: 0.02,
            simctlPath: mockSimctl,
            memoryConfig: MemoryGateConfig(bypass: true)
        )
        let pool = SimLeasePool(config: config)

        let opts = SimRunOptions(
            clean: true,
            boot: true,
            keepBooted: false,
            command: ["/bin/sh", "-c", "echo $SIM_ID:$SIM_SLOT > '\(outputFile)'"]
        )
        let status = pool.run(options: opts, onMessage: { _ in })
        #expect(status == 0)

        let out = try String(contentsOfFile: outputFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(out == "11111111-1111-1111-1111-111111111111:0")
        #expect(!pool.isLeased(udid: "11111111-1111-1111-1111-111111111111"))

        let simCalls = try String(contentsOfFile: simLog, encoding: .utf8)
        #expect(simCalls.contains("erase 11111111-1111-1111-1111-111111111111"))
        #expect(simCalls.contains("boot 11111111-1111-1111-1111-111111111111"))
        #expect(simCalls.contains("bootstatus 11111111-1111-1111-1111-111111111111 -b"))
        #expect(simCalls.contains("shutdown 11111111-1111-1111-1111-111111111111"))
    }

    @Test("Assigns distinct simulators to concurrent slots and reports isLeased while active")
    func concurrentSlotExclusivity() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let stateFile = (dir as NSString).appendingPathComponent("state.json")
        let simLog = (dir as NSString).appendingPathComponent("simctl.log")
        let assignmentsLog = (dir as NSString).appendingPathComponent("assignments.log")
        try writeInitialSimState(at: stateFile)
        let mockSimctl = try writeMockSimctl(at: dir, stateFile: stateFile, logFile: simLog)

        let config = SimLeaseConfig(
            poolDir: (dir as NSString).appendingPathComponent("pool"),
            slots: 2,
            timeoutSeconds: 10,
            pollInterval: 0.02,
            simctlPath: mockSimctl,
            memoryConfig: MemoryGateConfig(bypass: true)
        )
        let pool = SimLeasePool(config: config)

        let releaseGate = (dir as NSString).appendingPathComponent("release.gate")
        let group = DispatchGroup()
        let codes = LockedInt32Array()

        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let cmd = """
                echo $SIM_SLOT:$SIM_ID >> '\(assignmentsLog)'
                while [ ! -f '\(releaseGate)' ]; do sleep 0.02; done
                """
                let opts = SimRunOptions(
                    boot: false,
                    keepBooted: true,
                    command: ["/bin/sh", "-c", cmd]
                )
                let rc = pool.run(options: opts, onMessage: { _ in })
                codes.append(rc)
                group.leave()
            }
        }

        // Poll until both kernel leases are active simultaneously (avoids timing flakes).
        let waitDeadline = Date().addingTimeInterval(5.0)
        var bothLeased = false
        while Date() < waitDeadline {
            if pool.isLeased(udid: "11111111-1111-1111-1111-111111111111")
                && pool.isLeased(udid: "22222222-2222-2222-2222-222222222222")
            {
                bothLeased = true
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        FileManager.default.createFile(atPath: releaseGate, contents: Data())
        group.wait()

        #expect(codes.all() == [0, 0])
        #expect(bothLeased)
        #expect(!pool.isLeased(udid: "11111111-1111-1111-1111-111111111111"))
        #expect(!pool.isLeased(udid: "22222222-2222-2222-2222-222222222222"))

        let assigned = Set(
            try String(contentsOfFile: assignmentsLog, encoding: .utf8)
                .split(whereSeparator: \.isNewline)
                .map(String.init)
        )
        #expect(assigned == [
            "0:11111111-1111-1111-1111-111111111111",
            "1:22222222-2222-2222-2222-222222222222",
        ])
    }
}

private final class LockedInt32Array: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int32] = []

    func append(_ value: Int32) {
        lock.lock()
        items.append(value)
        lock.unlock()
    }

    func all() -> [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
