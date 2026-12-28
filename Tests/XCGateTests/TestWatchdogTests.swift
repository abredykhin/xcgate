import Foundation
import Testing
@testable import XCGateCore

@Suite("TestOutputParser and TestWatchdog")
struct TestWatchdogTests {
    private func makeTempDir() throws -> String {
        let path = NSTemporaryDirectory() + "xcgate-watchdog-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func writeExecutableScript(at path: String, body: String) throws {
        try body.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    @Test("Never mistakes XCTest 'Executed 0 tests' preamble for completion while Swift Testing runs")
    func ignoresXCTestZeroPreamble() {
        let preamble = """
        Test Suite 'All tests' started at 2026-05-01 10:00:00.000.
        Test Suite 'All tests' passed at 2026-05-01 10:00:00.001.
        \t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds
        ◇ Test run started.
        """
        #expect(TestOutputParser.parseVerdict(from: preamble) == nil)
    }

    @Test("Recognizes Swift Testing verdict after XCTest zero-test preamble")
    func swiftTestingAfterXCTestPreamble() {
        let log = """
        Test Suite 'All tests' passed at 2026-05-01 10:00:00.001.
        \t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds
        ◇ Test run started.
        ✔ Test run with 18 tests in 3 suites passed after 0.412 seconds.
        """
        #expect(TestOutputParser.parseVerdict(from: log) == .passed)
    }

    @Test("Propagates failures across mixed XCTest and Swift Testing suites")
    func mixedSuiteFailurePrecedence() {
        let xcFailedStPassed = """
        Test Suite 'All tests' failed at 2026-05-01 10:00:01.000.
        \t Executed 4 tests, with 1 failure (0 unexpected) in 0.120 seconds
        ✔ Test run with 10 tests in 2 suites passed after 0.050 seconds.
        """
        #expect(TestOutputParser.parseVerdict(from: xcFailedStPassed) == .failed)

        let xcPassedStFailed = """
        Test Suite 'All tests' passed at 2026-05-01 10:00:01.000.
        \t Executed 4 tests, with 0 failures (0 unexpected) in 0.120 seconds
        ✘ Test run with 10 tests in 2 suites failed after 0.050 seconds.
        """
        #expect(TestOutputParser.parseVerdict(from: xcPassedStFailed) == .failed)
    }

    @Test("Prioritizes explicit xcodebuild TEST SUCCEEDED/FAILED banners")
    func xcodebuildBanners() {
        #expect(TestOutputParser.parseVerdict(from: "** TEST SUCCEEDED **\n") == .passed)
        #expect(TestOutputParser.parseVerdict(from: "** TEST EXECUTE FAILED **\n") == .failed)
    }

    @Test("Splits test args into build-for-testing and test-without-building, keeping resultBundlePath only on run")
    func splitTestArguments() {
        let input = [
            "test",
            "-scheme", "DemoApp",
            "-destination", "id=SIM-1",
            "-resultBundlePath", "/tmp/out.xcresult",
            "-only-testing:DemoTests",
        ]
        let (buildArgs, runArgs) = BuildGate.splitTestArgs(input)

        #expect(buildArgs == [
            "build-for-testing",
            "-scheme", "DemoApp",
            "-destination", "id=SIM-1",
            "-only-testing:DemoTests",
        ])
        #expect(runArgs == [
            "test-without-building",
            "-scheme", "DemoApp",
            "-destination", "id=SIM-1",
            "-resultBundlePath", "/tmp/out.xcresult",
            "-only-testing:DemoTests",
        ])
    }

    @Test("Watchdog terminates hung test process after passed verdict silence grace and returns 0")
    func watchdogStopsHungPassedRun() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let script = (dir as NSString).appendingPathComponent("hang-pass.sh")
        try writeExecutableScript(at: script, body: """
        #!/bin/sh
        echo "Test Suite 'All tests' passed at 2026-05-01 10:00:00.001."
        echo "  Executed 0 tests, with 0 failures (0 unexpected) in 0.000 seconds"
        echo "Test run with 4 tests in 1 suite passed after 0.010 seconds."
        sleep 30
        """)

        let config = TestWatchdogConfig(exitGraceSeconds: 0.25, hardTimeoutSeconds: 5, pollInterval: 0.05)
        let exitCode = TestWatchdog.run(
            executable: script,
            arguments: [],
            config: config,
            forwardOutput: false,
            onMessage: { _ in }
        )
        #expect(exitCode == 0)
    }

    @Test("Watchdog terminates hung failed test run after grace and returns 65")
    func watchdogStopsHungFailedRun() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let script = (dir as NSString).appendingPathComponent("hang-fail.sh")
        try writeExecutableScript(at: script, body: """
        #!/bin/sh
        echo "** TEST FAILED **"
        sleep 30
        """)

        let config = TestWatchdogConfig(exitGraceSeconds: 0.25, hardTimeoutSeconds: 5, pollInterval: 0.05)
        let exitCode = TestWatchdog.run(
            executable: script,
            arguments: [],
            config: config,
            forwardOutput: false,
            onMessage: { _ in }
        )
        #expect(exitCode == 65)
    }

    @Test("Watchdog enforces hard timeout (exit 124) when process hangs with no verdict")
    func watchdogHardTimeout() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let script = (dir as NSString).appendingPathComponent("hang-silent.sh")
        try writeExecutableScript(at: script, body: """
        #!/bin/sh
        echo "Starting tests..."
        sleep 30
        """)

        let config = TestWatchdogConfig(exitGraceSeconds: 5, hardTimeoutSeconds: 0.35, pollInterval: 0.05)
        let exitCode = TestWatchdog.run(
            executable: script,
            arguments: [],
            config: config,
            forwardOutput: false,
            onMessage: { _ in }
        )
        #expect(exitCode == 124)
    }

    @Test("BuildGate splits test into gated build-for-testing followed by ungated test-without-building")
    func buildGateSplitsTestExecution() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let mockBin = (dir as NSString).appendingPathComponent("mock-xcodebuild.sh")
        let logFile = (dir as NSString).appendingPathComponent("invocations.log")
        try writeExecutableScript(at: mockBin, body: """
        #!/bin/sh
        echo "$@" >> "\(logFile)"
        echo "** TEST SUCCEEDED **"
        exit 0
        """)

        let config = BuildGateConfig(
            xcodebuildPath: mockBin,
            stateDir: dir,
            slots: 1,
            jobs: 4,
            timeoutSeconds: 5,
            pollInterval: 0.02,
            memoryConfig: MemoryGateConfig(bypass: true),
            testWatchdogConfig: TestWatchdogConfig(exitGraceSeconds: 2, hardTimeoutSeconds: 10, pollInterval: 0.05)
        )
        let gate = BuildGate(config: config)
        let status = gate.run(
            args: ["test", "-scheme", "App", "-resultBundlePath", "/tmp/r.xcresult"],
            forwardTestOutput: false,
            onMessage: { _ in }
        )
        #expect(status == 0)

        let lines = try String(contentsOfFile: logFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        #expect(lines.count == 2)
        #expect(lines[0] == "-jobs 4 build-for-testing -scheme App")
        #expect(lines[1] == "test-without-building -scheme App -resultBundlePath /tmp/r.xcresult")
    }
}
