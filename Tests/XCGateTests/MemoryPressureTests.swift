import Testing
@testable import XCGateCore

@Suite("MemoryPressure")
struct MemoryPressureTests {
    @Test("Allows builds and sims when system is healthy")
    func healthySystemAllows() {
        let snapshot = MemorySnapshot(
            pressureLevel: 1,
            swapUsedMB: 3072,
            reclaimableMB: 6144,
            bootedSimulators: 1,
            runningEmulators: 0
        )
        let config = MemoryGateConfig()

        #expect(MemoryPressureEvaluator.evaluate(snapshot: snapshot, config: config, kind: .build) == .allow)
        #expect(MemoryPressureEvaluator.evaluate(snapshot: snapshot, config: config, kind: .sim) == .allow)
    }

    @Test("Distinguishes cold swap from hot swap when RAM is reclaimable")
    func coldSwapWarnsInsteadOfDenying() {
        let coldSnapshot = MemorySnapshot(
            pressureLevel: 1,
            swapUsedMB: 15 * 1024,
            reclaimableMB: 5200,
            bootedSimulators: 1
        )
        let config = MemoryGateConfig()

        #expect(config.effectiveHardSwapGB(for: coldSnapshot) == 20)
        let decision = MemoryPressureEvaluator.evaluate(snapshot: coldSnapshot, config: config, kind: .build)
        if case .warn = decision {
            // Expected warning, not denial.
        } else {
            Issue.record("Expected .warn for cold swap, got \(decision)")
        }
    }

    @Test("Denies hot swap when kernel pressure is elevated and reclaimable RAM is low")
    func hotSwapDenies() {
        let hotSnapshot = MemorySnapshot(
            pressureLevel: 2,
            swapUsedMB: 12 * 1024,
            reclaimableMB: 1024,
            bootedSimulators: 2
        )
        let config = MemoryGateConfig()

        #expect(config.effectiveHardSwapGB(for: hotSnapshot) == 12)
        let decision = MemoryPressureEvaluator.evaluate(snapshot: hotSnapshot, config: config, kind: .build)
        #expect(decision.isDenied)
        #expect(decision.exitCode == 75)
    }

    @Test("Explicit hard swap override disables cold-swap promotion")
    func explicitHardSwapDisablesColdPromotion() {
        let snapshot = MemorySnapshot(
            pressureLevel: 1,
            swapUsedMB: 10 * 1024,
            reclaimableMB: 8192
        )
        let config = MemoryGateConfig.fromEnvironment(["XCGATE_HARD_SWAP_GB": "10"])

        #expect(config.hardSwapExplicitlySet)
        #expect(config.effectiveHardSwapGB(for: snapshot) == 10)
        #expect(MemoryPressureEvaluator.evaluate(snapshot: snapshot, config: config, kind: .build).isDenied)
    }

    @Test("Denies immediately at kernel pressure level 4 even with low swap")
    func criticalPressureLevelDenies() {
        let snapshot = MemorySnapshot(
            pressureLevel: 4,
            swapUsedMB: 1024,
            reclaimableMB: 512
        )
        let decision = MemoryPressureEvaluator.evaluate(snapshot: snapshot, config: MemoryGateConfig(), kind: .build)
        #expect(decision.isDenied)
        #expect(decision.exitCode == 75)
    }

    @Test("Enforces simulator budget only when target simulator is not already booted")
    func simulatorBudgetBehavior() {
        let atCapNotBooted = MemorySnapshot(
            pressureLevel: 1,
            swapUsedMB: 2048,
            reclaimableMB: 6000,
            bootedSimulators: 2,
            runningEmulators: 1,
            targetAlreadyBooted: false
        )
        let atCapAlreadyBooted = MemorySnapshot(
            pressureLevel: 1,
            swapUsedMB: 2048,
            reclaimableMB: 6000,
            bootedSimulators: 2,
            runningEmulators: 1,
            targetAlreadyBooted: true
        )
        let config = MemoryGateConfig(maxDevices: 3)

        #expect(MemoryPressureEvaluator.evaluate(snapshot: atCapNotBooted, config: config, kind: .sim).isDenied)
        #expect(MemoryPressureEvaluator.evaluate(snapshot: atCapAlreadyBooted, config: config, kind: .sim) == .allow)
        #expect(MemoryPressureEvaluator.evaluate(snapshot: atCapNotBooted, config: config, kind: .build) == .allow)
    }

    @Test("Bypass allows even under critical pressure")
    func bypassAllowsCritical() {
        let snapshot = MemorySnapshot(pressureLevel: 4, swapUsedMB: 24 * 1024, reclaimableMB: 128)
        let config = MemoryGateConfig(bypass: true)
        #expect(MemoryPressureEvaluator.evaluate(snapshot: snapshot, config: config, kind: .build) == .allow)
    }

    @Test("Parses macOS vm.swapusage strings across units")
    func parseSwapUsageFormats() {
        let lineMB = "total = 14336.00M  used = 13512.25M  free = 823.75M  (encrypted)"
        #expect(MemoryPressureMonitor.parseSwapUsage(lineMB) == 13512.25)

        let lineGB = "total = 16.00G  used = 8.50G  free = 7.50G  (encrypted)"
        #expect(MemoryPressureMonitor.parseSwapUsage(lineGB) == 8704.0)

        #expect(MemoryPressureMonitor.parseSwapUsage("unrelated output") == nil)
    }

    @Test("Parses Apple Silicon and Intel vm_stat output for reclaimable RAM")
    func parseVMStatOutput() {
        let sampleArm64 = """
        Mach Virtual Memory Statistics: (page size of 16384 bytes)
        Pages free:                               102400.
        Pages active:                             400000.
        Pages inactive:                           204800.
        Pages speculative:                         20480.
        Pages wired down:                         150000.
        """
        // (102400 + 204800 + 20480) = 327680 pages * 16384 bytes = 5120 MB
        #expect(MemoryPressureMonitor.parseVMStat(sampleArm64) == 5120)

        let sampleIntel = """
        Mach Virtual Memory Statistics: (page size of 4096 bytes)
        Pages free:                               262144.
        Pages inactive:                           262144.
        Pages speculative:                             0.
        """
        // 524288 * 4096 bytes = 2048 MB
        #expect(MemoryPressureMonitor.parseVMStat(sampleIntel) == 2048)
    }

    @Test("Reads test environment overrides deterministically")
    func readSnapshotUsesTestOverrides() {
        let env: [String: String] = [
            "XCGATE_TEST_PRESSURE_LEVEL": "2",
            "XCGATE_TEST_SWAP_MB": "8192",
            "XCGATE_TEST_RECLAIMABLE_MB": "2048",
            "XCGATE_TEST_SIMS": "2",
            "XCGATE_TEST_EMUS": "1",
            "XCGATE_TEST_TARGET_BOOTED": "1",
        ]
        let snap = MemoryPressureMonitor.readSnapshot(environment: env)
        #expect(snap.pressureLevel == 2)
        #expect(snap.swapUsedGB == 8)
        #expect(snap.reclaimableMB == 2048)
        #expect(snap.bootedSimulators == 2)
        #expect(snap.runningEmulators == 1)
        #expect(snap.totalDevices == 3)
        #expect(snap.targetAlreadyBooted)
    }
}
