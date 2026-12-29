# xcgate Architecture Notes

## Kernel locks (`Darwin.flock` + `O_CLOEXEC`)

Every build queue slot, simulator pool slot, and per-UDID simulator lock uses an exclusive `flock` lock under `/tmp/xcgate` opened with `0o600` and `O_CLOEXEC`.

- Child processes (`xcodebuild`, `simctl`, test runners) never inherit the lock file descriptor.
- If a coding agent or terminal tab dies with `SIGKILL`, the macOS kernel closes the descriptor and releases the lock immediately without stale PID lockfiles.

## Hot vs. cold swap memory gate

macOS allocates swap files dynamically on demand, so `used / total` from `vm.swapusage` routinely reads 90%+ even when gigabytes of inactive pages are immediately reclaimable. `xcgate` combines `kern.memorystatus_vm_pressure_level`, `vm.swapusage` absolute GB, and `host_statistics64` reclaimable RAM (`free + inactive + speculative`) to allow cold swap up to `XCGATE_COLD_SWAP_GB` while still denying hot swap thrash at `XCGATE_HARD_SWAP_GB`.

## Combined XCTest + Swift Testing watchdog

When a target contains Swift Testing suites, `xcodebuild test-without-building` prints an XCTest preamble (`Executed 0 tests`) before Swift Testing starts. `TestOutputParser` ignores zero-test XCTest preambles and waits for either an explicit `TEST SUCCEEDED/FAILED` banner or a Swift Testing summary before starting the silence-grace exit timer.
