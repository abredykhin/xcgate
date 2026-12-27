import Foundation
import Testing
@testable import XCGateCore

@Suite("BuildGate")
struct BuildGateTests {
    private func makeTempDir() throws -> String {
        let path = NSTemporaryDirectory() + "xcgate-build-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func writeExecutableScript(at path: String, body: String) throws {
        try body.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    @Test("Injects -jobs only when caller did not specify it")
    func injectsJobsFlag() {
        let added = BuildGate.injectJobsIfMissing(in: ["build", "-scheme", "Demo"], jobs: 4)
        #expect(added == ["-jobs", "4", "build", "-scheme", "Demo"])

        let preserved = BuildGate.injectJobsIfMissing(in: ["build", "-jobs", "2", "-scheme", "Demo"], jobs: 4)
        #expect(preserved == ["build", "-jobs", "2", "-scheme", "Demo"])
    }

    @Test("Normalizes missing action without duplicating an explicit action")
    func normalizesAction() {
        #expect(BuildGate.normalizedArgs(["-scheme", "Demo"], defaultAction: .build) == ["build", "-scheme", "Demo"])
        #expect(BuildGate.normalizedArgs(["archive", "-scheme", "Demo"], defaultAction: .build) == ["archive", "-scheme", "Demo"])
    }

    @Test("Serializes concurrent builds behind a single slot with mock xcodebuild")
    func serializesConcurrentBuilds() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let mockBin = (dir as NSString).appendingPathComponent("mock-xcodebuild.sh")
        let eventsLog = (dir as NSString).appendingPathComponent("events.log")
        let argsLog = (dir as NSString).appendingPathComponent("args.log")

        let script = """
        #!/bin/sh
        echo "$@" >> "\(argsLog)"
        echo "START $$" >> "\(eventsLog)"
        sleep 0.25
        echo "END $$" >> "\(eventsLog)"
        exit 0
        """
        try writeExecutableScript(at: mockBin, body: script)

        let config = BuildGateConfig(
            xcodebuildPath: mockBin,
            stateDir: dir,
            slots: 1,
            jobs: 4,
            timeoutSeconds: 10,
            pollInterval: 0.02,
            memoryConfig: MemoryGateConfig(bypass: true)
        )
        let gate = BuildGate(config: config, environment: ProcessInfo.processInfo.environment)

        let group = DispatchGroup()
        let codes = LockedCodes()

        for id in ["A", "B"] {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let code = gate.run(args: ["build", "-scheme", id], onMessage: { _ in })
                codes.append(code)
                group.leave()
            }
        }
        group.wait()

        #expect(codes.all() == [0, 0])

        let events = try String(contentsOfFile: eventsLog, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        #expect(events.count == 4)
        // Strict non-overlapping sequence: START p1, END p1, START p2, END p2
        #expect(events[0].hasPrefix("START "))
        #expect(events[1] == events[0].replacingOccurrences(of: "START ", with: "END "))
        #expect(events[2].hasPrefix("START "))
        #expect(events[3] == events[2].replacingOccurrences(of: "START ", with: "END "))

        let capturedArgs = try String(contentsOfFile: argsLog, encoding: .utf8)
        #expect(capturedArgs.contains("-jobs 4 build -scheme A"))
        #expect(capturedArgs.contains("-jobs 4 build -scheme B"))
    }

    @Test("Denies build with exit 75 when memory pressure is critical")
    func deniesUnderCriticalMemoryPressure() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let config = BuildGateConfig(
            xcodebuildPath: "/usr/bin/true",
            stateDir: dir,
            slots: 1,
            jobs: 4,
            timeoutSeconds: 2,
            memoryConfig: MemoryGateConfig()
        )
        let env: [String: String] = [
            "XCGATE_TEST_PRESSURE_LEVEL": "4",
            "XCGATE_TEST_SWAP_MB": "16384",
            "XCGATE_TEST_RECLAIMABLE_MB": "512",
            "XCGATE_TEST_SIMS": "2",
        ]
        let gate = BuildGate(config: config, environment: env)
        let exitCode = gate.run(args: ["build"], onMessage: { _ in })
        #expect(exitCode == 75)
    }
}

private final class LockedCodes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int32] = []

    func append(_ code: Int32) {
        lock.lock()
        values.append(code)
        lock.unlock()
    }

    func all() -> [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
