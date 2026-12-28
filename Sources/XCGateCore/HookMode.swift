import Foundation

public enum HookCommandMatcher {
    /// Inspects a shell command string and returns the allocation kind (`.build` or `.sim`)
    /// if any pipeline/chain segment invokes an allocating Xcode build or simulator/emulator boot
    /// at command position. Returns `nil` for non-allocating commands (such as `echo xcodebuild`,
    /// `git log`, or `xcrun simctl list`).
    public static func matchAllocationKind(in command: String) -> MemoryCheckKind? {
        let segments = splitCommandSegments(command)
        var detected: MemoryCheckKind?

        for segment in segments {
            let tokens = tokenizeSegment(segment)
            guard !tokens.isEmpty else { continue }

            var idx = 0
            while idx < tokens.count {
                let tok = tokens[idx]
                if isEnvAssignment(tok) {
                    idx += 1
                    continue
                }
                if tok == "env" {
                    idx += 1
                    while idx < tokens.count && (isEnvAssignment(tokens[idx]) || tokens[idx].hasPrefix("-")) {
                        idx += 1
                    }
                    continue
                }
                if tok == "sudo" {
                    idx += 1
                    while idx < tokens.count && tokens[idx].hasPrefix("-") {
                        idx += 1
                    }
                    continue
                }
                break
            }

            guard idx < tokens.count else { continue }
            let cmdBase = (tokens[idx] as NSString).lastPathComponent
            let rest = Array(tokens.dropFirst(idx + 1))

            switch cmdBase {
            case "xcodebuild":
                return .build
            case "emulator":
                detected = .sim
            case "simctl":
                if rest.first == "boot" {
                    detected = .sim
                }
            case "xcrun":
                if rest.first == "xcodebuild" {
                    return .build
                }
                if rest.count >= 2 && rest[0] == "simctl" && rest[1] == "boot" {
                    detected = .sim
                }
            case "xcgate":
                if let sub = rest.first {
                    if sub == "build" || sub == "test" {
                        return .build
                    }
                    if sub == "sim" && rest.dropFirst().first == "run" {
                        detected = .sim
                    }
                }
            default:
                break
            }
        }

        return detected
    }

    private static func isEnvAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq > token.startIndex else {
            return false
        }
        let name = token[..<eq]
        guard let first = name.first, first.isLetter || first == "_" else {
            return false
        }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func splitCommandSegments(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(command)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingle {
                current.append(ch)
                escaped = true
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                i += 1
                continue
            }

            if !inSingle && !inDouble {
                if ch == ";" || ch == "\n" {
                    segments.append(current)
                    current = ""
                    i += 1
                    continue
                }
                if ch == "&" || ch == "|" {
                    segments.append(current)
                    current = ""
                    if i + 1 < chars.count && chars[i + 1] == ch {
                        i += 2
                    } else {
                        i += 1
                    }
                    continue
                }
            }

            current.append(ch)
            i += 1
        }

        if !current.isEmpty {
            segments.append(current)
        }
        return segments
    }

    private static func tokenizeSegment(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        for ch in segment {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            if !inSingle && !inDouble && ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }

        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }
}

private struct HookInputPayload: Decodable {
    struct ToolInput: Decodable {
        let command: String?
    }
    let tool_input: ToolInput?
}

public struct HookSpecificOutput: Sendable, Equatable, Codable {
    public let hookEventName: String
    public let permissionDecision: String?
    public let permissionDecisionReason: String?
    public let additionalContext: String?

    public init(
        hookEventName: String = "PreToolUse",
        permissionDecision: String? = nil,
        permissionDecisionReason: String? = nil,
        additionalContext: String? = nil
    ) {
        self.hookEventName = hookEventName
        self.permissionDecision = permissionDecision
        self.permissionDecisionReason = permissionDecisionReason
        self.additionalContext = additionalContext
    }
}

public struct HookOutputPayload: Sendable, Equatable, Codable {
    public let systemMessage: String?
    public let hookSpecificOutput: HookSpecificOutput

    public init(systemMessage: String? = nil, hookSpecificOutput: HookSpecificOutput) {
        self.systemMessage = systemMessage
        self.hookSpecificOutput = hookSpecificOutput
    }
}

public enum HookMode {
    /// Evaluates PreToolUse JSON stdin payload and returns an encoded JSON response string
    /// when a warning or denial is needed, or `nil` for silent allow.
    public static func evaluate(
        stdinData: Data,
        config: MemoryGateConfig = MemoryGateConfig.fromEnvironment(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        autoReap: Bool = true
    ) -> String? {
        if config.bypass {
            return nil
        }

        guard !stdinData.isEmpty,
              let input = try? JSONDecoder().decode(HookInputPayload.self, from: stdinData),
              let command = input.tool_input?.command,
              !command.isEmpty
        else {
            return nil
        }

        guard let kind = HookCommandMatcher.matchAllocationKind(in: command) else {
            return nil
        }

        var snapshot = MemoryPressureMonitor.readSnapshot(environment: environment)
        var decision = MemoryPressureEvaluator.evaluate(snapshot: snapshot, config: config, kind: kind)
        if decision == .allow {
            return nil
        }

        var reapedCount = 0
        if autoReap && environment["XCGATE_TEST_SIMS"] == nil {
            let reapConfig = SimReaperConfig.fromEnvironment(
                environment,
                apply: true,
                aggressive: decision.isDenied
            )
            let reapReport = SimReaper(config: reapConfig).reap()
            reapedCount = reapReport.stoppedCount
            if reapedCount > 0 {
                Thread.sleep(forTimeInterval: 1.0)
                snapshot = MemoryPressureMonitor.readSnapshot(environment: environment)
                decision = MemoryPressureEvaluator.evaluate(
                    snapshot: snapshot,
                    config: config,
                    kind: kind,
                    reapedCount: reapedCount
                )
            }
        }

        let payload: HookOutputPayload
        switch decision {
        case .allow:
            return nil
        case .warn(let msg):
            payload = HookOutputPayload(
                systemMessage: msg,
                hookSpecificOutput: HookSpecificOutput(additionalContext: msg)
            )
        case .deny(let reason):
            payload = HookOutputPayload(
                systemMessage: nil,
                hookSpecificOutput: HookSpecificOutput(
                    permissionDecision: "deny",
                    permissionDecisionReason: reason
                )
            )
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
