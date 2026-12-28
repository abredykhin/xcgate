import Foundation
import Testing
@testable import XCGateCore

@Suite("HookMode and CommandMatcher")
struct HookModeTests {
    @Test("Matches allocating build and simulator boot commands at command position")
    func matchesAllocatingCommands() {
        #expect(HookCommandMatcher.matchAllocationKind(in: "xcodebuild -scheme App build") == .build)
        #expect(HookCommandMatcher.matchAllocationKind(in: "FOO=1 /usr/bin/xcodebuild test") == .build)
        #expect(HookCommandMatcher.matchAllocationKind(in: "cd ios && xcrun xcodebuild build") == .build)
        #expect(HookCommandMatcher.matchAllocationKind(in: "xcrun simctl boot 1111-2222") == .sim)
        #expect(HookCommandMatcher.matchAllocationKind(in: "env BAR=2 xcgate sim run -- ./smoke.sh") == .sim)
        #expect(HookCommandMatcher.matchAllocationKind(in: "xcgate test -scheme App") == .build)
    }

    @Test("Ignores non-allocating commands and string arguments mentioning xcodebuild")
    func ignoresNonAllocatingCommands() {
        #expect(HookCommandMatcher.matchAllocationKind(in: "echo xcodebuild") == nil)
        #expect(HookCommandMatcher.matchAllocationKind(in: "git commit -m \"fix xcodebuild flags\"") == nil)
        #expect(HookCommandMatcher.matchAllocationKind(in: "xcrun simctl list devices") == nil)
        #expect(HookCommandMatcher.matchAllocationKind(in: "swift test") == nil)
        #expect(HookCommandMatcher.matchAllocationKind(in: "ls -la /tmp/xcgate") == nil)
    }

    @Test("Returns nil (silent allow) when system is healthy")
    func silentAllowWhenHealthy() {
        let payload = Data(#"{"tool_name":"Bash","tool_input":{"command":"xcodebuild build -scheme App"}}"#.utf8)
        let env: [String: String] = [
            "XCGATE_TEST_PRESSURE_LEVEL": "1",
            "XCGATE_TEST_SWAP_MB": "2048",
            "XCGATE_TEST_RECLAIMABLE_MB": "6144",
            "XCGATE_TEST_SIMS": "1",
        ]
        let out = HookMode.evaluate(stdinData: payload, environment: env, autoReap: false)
        #expect(out == nil)
    }

    @Test("Returns PreToolUse deny JSON when memory pressure is critical")
    func returnsDenyJSONUnderCriticalPressure() throws {
        let payload = Data(#"{"tool_name":"Bash","tool_input":{"command":"xcrun simctl boot AAAA"}}"#.utf8)
        let env: [String: String] = [
            "XCGATE_TEST_PRESSURE_LEVEL": "4",
            "XCGATE_TEST_SWAP_MB": "16384",
            "XCGATE_TEST_RECLAIMABLE_MB": "512",
            "XCGATE_TEST_SIMS": "2",
        ]
        let raw = try #require(HookMode.evaluate(stdinData: payload, environment: env, autoReap: false))
        let decoded = try JSONDecoder().decode(HookOutputPayload.self, from: Data(raw.utf8))
        #expect(decoded.hookSpecificOutput.hookEventName == "PreToolUse")
        #expect(decoded.hookSpecificOutput.permissionDecision == "deny")
        #expect(decoded.hookSpecificOutput.permissionDecisionReason?.contains("Memory critical") == true)
    }

    @Test("Returns PreToolUse warning JSON when swap is above soft threshold")
    func returnsWarnJSONOnSoftSwap() throws {
        let payload = Data(#"{"tool_name":"Bash","tool_input":{"command":"xcodebuild build"}}"#.utf8)
        let env: [String: String] = [
            "XCGATE_TEST_PRESSURE_LEVEL": "1",
            "XCGATE_TEST_SWAP_MB": "8192",
            "XCGATE_TEST_RECLAIMABLE_MB": "6144",
            "XCGATE_TEST_SIMS": "1",
        ]
        let raw = try #require(HookMode.evaluate(stdinData: payload, environment: env, autoReap: false))
        let decoded = try JSONDecoder().decode(HookOutputPayload.self, from: Data(raw.utf8))
        #expect(decoded.hookSpecificOutput.permissionDecision == nil)
        #expect(decoded.systemMessage?.contains("Memory pressure") == true)
        #expect(decoded.hookSpecificOutput.additionalContext == decoded.systemMessage)
    }

    @Test("Handles malformed or empty stdin gracefully without blocking tool calls")
    func malformedInputFailsOpen() {
        #expect(HookMode.evaluate(stdinData: Data(), autoReap: false) == nil)
        #expect(HookMode.evaluate(stdinData: Data("not json".utf8), autoReap: false) == nil)
    }
}
