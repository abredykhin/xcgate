import Darwin
import Foundation

public enum TestVerdict: String, Sendable, Equatable {
    case passed
    case failed
}

/// Parses combined XCTest, Swift Testing, and `xcodebuild` banner output.
///
/// Specifically handles the mixed-suite trap where XCTest prints:
///   `Test Suite 'All tests' passed ...`
///   `Executed 0 tests, with 0 failures ...`
/// before Swift Testing starts executing tests. Zero-test XCTest preambles are
/// never treated as suite completion.
public struct TestOutputParser: Sendable, Equatable {
    private var bannerVerdict: TestVerdict?
    private var xcLastState: TestVerdict?
    private var xcExpectCount = false
    private var xcNonZero = false
    private var xcZeroOnly = false
    private var xcFailed = false
    private var stSeen = false
    private var stFailed = false

    public init() {}

    public mutating func feedLine(_ rawLine: String) {
        let line = rawLine.trimmingCharacters(in: .newlines)
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        if trimmed == "** TEST SUCCEEDED **" || trimmed == "** TEST EXECUTE SUCCEEDED **" {
            bannerVerdict = .passed
            xcExpectCount = false
            return
        }
        if trimmed == "** TEST FAILED **" || trimmed == "** TEST EXECUTE FAILED **" {
            bannerVerdict = .failed
            xcExpectCount = false
            return
        }

        if line.hasPrefix("Test Suite 'All tests' ") || line.hasPrefix("Test Suite 'Selected tests' ") {
            if line.contains(" passed") {
                xcLastState = .passed
                xcExpectCount = true
                return
            } else if line.contains(" failed") {
                xcLastState = .failed
                xcExpectCount = true
                return
            }
        }

        if xcExpectCount, let count = Self.parseExecutedCount(trimmed) {
            xcExpectCount = false
            if count > 0 {
                xcNonZero = true
                if xcLastState == .failed {
                    xcFailed = true
                }
            } else {
                xcZeroOnly = true
            }
            return
        }

        xcExpectCount = false

        if let stResult = Self.parseSwiftTestingLine(trimmed) {
            stSeen = true
            if stResult == .failed {
                stFailed = true
            }
        }
    }

    public mutating func feedText(_ text: String) {
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            feedLine(String(line))
        }
    }

    public var verdict: TestVerdict? {
        if let bannerVerdict {
            return bannerVerdict
        }
        if stSeen {
            return (stFailed || xcFailed) ? .failed : .passed
        }
        if let xcLastState, xcNonZero || !xcZeroOnly {
            return (xcLastState == .failed || xcFailed) ? .failed : .passed
        }
        return nil
    }

    public static func parseVerdict(from logText: String) -> TestVerdict? {
        var parser = TestOutputParser()
        parser.feedText(logText)
        return parser.verdict
    }

    private static func parseExecutedCount(_ line: String) -> Int? {
        guard let range = line.range(of: "Executed ") else { return nil }
        let tail = line[range.upperBound...]
        let digits = tail.prefix { $0.isNumber }
        guard !digits.isEmpty, let count = Int(digits) else { return nil }
        let afterDigits = tail[digits.endIndex...]
        guard afterDigits.hasPrefix(" test") else { return nil }
        return count
    }

    private static func parseSwiftTestingLine(_ line: String) -> TestVerdict? {
        guard let range = line.range(of: "Test run with ") else { return nil }
        let tail = line[range.upperBound...]
        let digits = tail.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        let rest = tail[digits.endIndex...]
        guard rest.hasPrefix(" test") else { return nil }
        if rest.contains(" failed") {
            return .failed
        }
        if rest.contains(" passed") {
            return .passed
        }
        return nil
    }
}

public struct TestWatchdogConfig: Sendable, Equatable {
    public var exitGraceSeconds: TimeInterval
    public var hardTimeoutSeconds: TimeInterval
    public var pollInterval: TimeInterval

    public init(
        exitGraceSeconds: TimeInterval = 120,
        hardTimeoutSeconds: TimeInterval = 2700,
        pollInterval: TimeInterval = 0.5
    ) {
        self.exitGraceSeconds = max(0, exitGraceSeconds)
        self.hardTimeoutSeconds = max(0, hardTimeoutSeconds)
        self.pollInterval = max(0.02, pollInterval)
    }

    public static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment
    ) -> TestWatchdogConfig {
        let grace = env["XCGATE_TEST_EXIT_GRACE_SECONDS"].flatMap(TimeInterval.init) ?? 120
        let timeout = env["XCGATE_TEST_TIMEOUT_SECONDS"].flatMap(TimeInterval.init) ?? 2700
        return TestWatchdogConfig(
            exitGraceSeconds: grace,
            hardTimeoutSeconds: timeout
        )
    }
}

public enum TestWatchdog {
    /// Executes a test runner subprocess while monitoring stdout/stderr for post-verdict hangs
    /// and hard timeouts.
    ///
    /// - If tests print a completion verdict and output goes silent for `exitGraceSeconds` while
    ///   `xcodebuild` fails to exit, terminates the process tree and returns `0` (passed) or `65` (failed).
    /// - If total elapsed time exceeds `hardTimeoutSeconds` (when > 0), terminates and returns `124`.
    public static func run(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        config: TestWatchdogConfig = TestWatchdogConfig(),
        forwardOutput: Bool = true,
        onMessage: (@Sendable (String) -> Void)? = nil
    ) -> Int32 {
        let log: @Sendable (String) -> Void = onMessage ?? { msg in
            fputs("\(msg)\n", stderr)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let state = WatchdogState()

        do {
            try process.run()
        } catch {
            log("xcgate: failed to launch \(executable): \(error.localizedDescription)")
            return 127
        }

        let pid = process.processIdentifier

        let stdoutThread = Thread {
            Self.pump(
                handle: stdoutPipe.fileHandleForReading,
                to: forwardOutput ? FileHandle.standardOutput : nil,
                state: state
            )
        }
        let stderrThread = Thread {
            Self.pump(
                handle: stderrPipe.fileHandleForReading,
                to: forwardOutput ? FileHandle.standardError : nil,
                state: state
            )
        }
        stdoutThread.start()
        stderrThread.start()

        let startedAt = Date()
        var forcedExitCode: Int32?

        while process.isRunning {
            let now = Date()
            let snapshot = state.snapshot(now: now)

            if let verdict = snapshot.verdict,
               let stableSince = snapshot.verdictStableSince,
               now.timeIntervalSince(stableSince) >= config.exitGraceSeconds
            {
                log(
                    "xcgate: tests \(verdict.rawValue), but test runner stayed alive after "
                        + "\(Int(config.exitGraceSeconds))s of silence; terminating process tree."
                )
                stopProcessTree(pid: pid)
                forcedExitCode = (verdict == .passed) ? 0 : 65
                break
            }

            if config.hardTimeoutSeconds > 0,
               now.timeIntervalSince(startedAt) >= config.hardTimeoutSeconds
            {
                log(
                    "xcgate: test run exceeded \(Int(config.hardTimeoutSeconds))s hard timeout; "
                        + "terminating process tree."
                )
                stopProcessTree(pid: pid)
                forcedExitCode = 124
                break
            }

            Thread.sleep(forTimeInterval: config.pollInterval)
        }

        process.waitUntilExit()
        state.flushLineBuffers()

        if let forcedExitCode {
            return forcedExitCode
        }
        if process.terminationReason == .uncaughtSignal {
            return 128 + process.terminationStatus
        }
        return process.terminationStatus
    }

    private static func pump(
        handle: FileHandle,
        to destination: FileHandle?,
        state: WatchdogState
    ) {
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty {
                break
            }
            if let destination {
                try? destination.write(contentsOf: chunk)
            }
            state.ingest(chunk)
        }
    }

    public static func stopProcessTree(pid: pid_t) {
        _ = ProcessRunner.run(executable: "/usr/bin/pkill", arguments: ["-TERM", "-P", String(pid)])
        _ = kill(pid, SIGTERM)

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if kill(pid, 0) != 0 && errno == ESRCH {
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        _ = ProcessRunner.run(executable: "/usr/bin/pkill", arguments: ["-KILL", "-P", String(pid)])
        _ = kill(pid, SIGKILL)
    }
}

private final class WatchdogState: @unchecked Sendable {
    private let lock = NSLock()
    private var parser = TestOutputParser()
    private var buffer = ""
    private var totalBytes = 0
    private var lastByteCount = 0
    private var lastVerdict: TestVerdict?
    private var verdictStableSince: Date?

    struct Snapshot: Sendable {
        let verdict: TestVerdict?
        let verdictStableSince: Date?
    }

    func ingest(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        let now = Date()

        lock.lock()
        defer { lock.unlock() }

        totalBytes += data.count
        buffer.append(text)

        while let newlineIndex = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<newlineIndex])
            buffer.removeSubrange(...newlineIndex)
            parser.feedLine(line)
        }

        updateVerdictClock(now: now)
    }

    func flushLineBuffers() {
        lock.lock()
        defer { lock.unlock() }
        if !buffer.isEmpty {
            parser.feedLine(buffer)
            buffer = ""
        }
    }

    func snapshot(now: Date) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        updateVerdictClock(now: now)
        return Snapshot(verdict: parser.verdict, verdictStableSince: verdictStableSince)
    }

    private func updateVerdictClock(now: Date) {
        let current = parser.verdict
        if let current {
            if verdictStableSince == nil || current != lastVerdict || totalBytes != lastByteCount {
                verdictStableSince = now
                lastVerdict = current
            }
        } else {
            verdictStableSince = nil
            lastVerdict = nil
        }
        lastByteCount = totalBytes
    }
}
