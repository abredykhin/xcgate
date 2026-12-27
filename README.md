# xcgate

[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?style=flat-square&logo=apple&logoColor=white)](#install)
[![Zero Dependencies](https://img.shields.io/badge/dependencies-0-34d399?style=flat-square)](#install)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)

**Stop parallel AI coding agents from melting your Mac with concurrent Xcode builds and colliding iOS Simulators.**

![xcgate overview](docs/assets/hero.png)

When you run 2 to 5 parallel AI coding agents (Claude Code, Codex, Cursor, or custom agent loops) across git worktrees on a 16-32 GB Apple Silicon Mac, Xcode and CoreSimulator were never designed for it. `xcgate` is a single zero-dependency Swift 6 CLI that puts a kernel-locked compile queue, an exclusive simulator lease pool, and a real macOS memory pressure gate in front of every agent.

## ⚡ Why this exists

Run 3+ AI coding agents on the same Mac and the same four things break every afternoon:

1. **Compile fan-out causes swap thrash.** Unbounded `swift-frontend` trees from multiple builds exhaust physical RAM, stalling every session and triggering kernel jetsam kills.
2. **Shared simulators collide.** Two sessions booting, installing onto, or erasing the same UDID produce flaky `simctl` failures, broken UI tests, and `0x8BADF00D` watchdogs.
3. **Naive swap monitors false-alarm.** macOS grows swap files dynamically on demand. Reading `used / total` from `vm.swapusage` reports 95% swap usage even when 6 GB of RAM is reclaimable and kernel VM pressure is normal.
4. **Idle simulators and hung test runners leak resources.** CoreSimulator daemons write to `data/tmp` and `Library/Caches` every few minutes, defeating naive mtime idle checks, and `xcodebuild test` can hang after printing test verdicts.

## 🧱 How it works

```text
  Agent 1          Agent 2          Agent 3  
      |                |                |
      v                v                v
  +---------------------------------------------+
  |                   xcgate                    |
  +---------------------------------------------+
    |              |               |          |
    v              v               v          v
 [Memory Gate] [Build Gate]   [Sim Pool]   [Reaper / Clean]
  sysctlbyname  FIFO queue     FIFO queue   Real mtime only:
  host_stats64  flock slot-0   flock slot-N  - device.plist
  Hot vs Cold   -jobs 4 cap    flock udid-X  - Bundle/App
  swap check    test split +   SIM_ID export - released/
                hang watchdog  auto-shutdown (ignores tmp/Caches)
```

All locks live under `/tmp/xcgate` using `Darwin.flock` opened with `O_CLOEXEC`. Child processes never inherit lock descriptors, and if a session is killed with `SIGKILL`, the kernel releases its locks immediately.

## 📦 Install

### Swift Package Manager

Requires macOS 14+ and Swift 6:

```bash
git clone https://github.com/abredykhin/xcgate.git
cd xcgate
swift build -c release
cp .build/release/xcgate /usr/local/bin/xcgate
```

### Homebrew (from formula)

```bash
brew install --build-from-source Formula/xcgate.rb
```

## 🛠️ Usage

### 1. Inspect host memory pressure (`doctor`)

```bash
xcgate doctor
```

```text
xcgate 0.1.0
State directory:    /tmp/xcgate
VM pressure:        level 1 (normal)
Swap used:          4.18 GB (soft 6 GB, hard 20 GB [cold-swap cap])
Reclaimable RAM:    6412 MB
Running devices:    1/3 (iOS sims: 1, Android emus: 0)
Build gate:         allow
Simulator gate:     allow
```

Use `--json` for scripts and dashboards.

### 2. Queue Xcode builds (`build`)

Serializes concurrent compiles behind a FIFO `flock` queue and injects `-jobs 4` if not already set:

```bash
xcgate build -scheme MyApp -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/dd
```

### 3. Split and watch test runs (`test`)

Automatically splits `test` into two phases so compiling never blocks while tests execute:

1. `build-for-testing` runs inside the FIFO compile slot (with `-resultBundlePath` stripped from the compile step).
2. The compile slot is released.
3. `test-without-building` runs ungated under the hang watchdog, parsing combined XCTest + Swift Testing output.

```bash
xcgate test -scheme MyApp -destination "id=$SIM_ID" -resultBundlePath .build/tests.xcresult
```

### 4. Lease an exclusive simulator (`sim`)

Acquires an exclusive slot and per-UDID kernel lock, avoids foldable defaults unless requested via `--type`, exports `SIM_ID` and `SIM_SLOT` to the child command, and shuts the simulator down on exit:

```bash
xcgate sim run --clean -- sh -c 'xcrun simctl install "$SIM_ID" MyApp.app && xcrun simctl launch "$SIM_ID" com.example.app'
```

Common flags:

- `--type "iPad Pro 13-inch"`: lease a pool simulator for a specific device type
- `--udid <UDID>`: exclusively lock an existing simulator UDID
- `--no-boot`: skip booting (useful when delegating launch to `xcodebuild test-without-building`)
- `--keep-booted`: leave the simulator running after exit
- `--clean`: shut down and erase the simulator before booting

Check leases or test a single UDID in scripts:

```bash
xcgate status
xcgate sim status
xcgate sim is-leased 11111111-1111-1111-1111-111111111111
```

Example `xcgate status` output:

```text
=== Build gate (/tmp/xcgate/build, slots=1) ===
  ACTIVE  slot-0

=== Simulator pool (/tmp/xcgate/sim-pool, slots=2) ===
  ACTIVE  slot-0  11111111-1111-1111-1111-111111111111  pid=41822  cmd=sh -c ./run-ui-tests.sh
=== Booted iOS simulators ===
  xcgate Pool iPhone 0 (11111111-1111-1111-1111-111111111111)
```

### 5. Reap idle simulators (`reap`) and reclaim disk (`clean`)

Both commands default to dry-run and require `--apply` to take action.

```bash
xcgate reap
xcgate reap --apply
xcgate reap --apply --aggressive
```

```text
=== Reap idle simulators (dry run - pass --apply to act) - idle threshold 30m ===
  SPARE (active lease)  xcgate Pool iPhone 0
  STOP  xcgate Pool iPhone 1  (unleased pool sim, idle 19m)
  STOP  iPhone 17 Pro  (idle 74m)

Nothing was stopped (2 candidate(s)). Re-run with --apply to act on the list above.
```

Reclaim stale `DerivedData` directories and dead ephemeral simulators (always sparing booted, leased, and recently modified paths):

```bash
xcgate clean
xcgate clean --apply
```

### 6. PreToolUse hook mode (`hook`)

Drop `xcgate hook` into your coding agent's `PreToolUse` hook config (such as Claude Code), `xcgate hook` reads stdin JSON, checks whether the command invokes `xcodebuild` or `simctl boot` at command position, evaluates live memory pressure, and returns structured allow, warn, or deny JSON while always exiting `0`:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "xcgate hook"
          }
        ]
      }
    ]
  }
}
```


## 🤖 Using with AI coding agents

Drop this snippet into your `AGENTS.md` or `CLAUDE.md` so every parallel agent shares the Mac safely:

```markdown
- Run Xcode compiles and tests through `xcgate build` / `xcgate test` instead of bare `xcodebuild`.
- Wrap simulator installs, launches, screenshots, and UI tests in `xcgate sim run -- <cmd>` (uses `$SIM_ID` and shuts down cleanly on exit).
- Check `xcgate doctor` before starting heavy parallel runs.
```

## ⚙️ Configuration

| Variable | Default | Description |
| --- | --- | --- |
| `XCGATE_STATE_DIR` | `/tmp/xcgate` | Root directory for build and simulator pool state |
| `XCGATE_BUILD_SLOTS` | `1` | Concurrent gated compile slots |
| `XCGATE_BUILD_JOBS` | `4` | Default `-jobs` limit injected into `xcodebuild` |
| `XCGATE_BUILD_TIMEOUT_SECONDS` | `1800` | Maximum seconds to wait for a compile slot |
| `XCGATE_TEST_EXIT_GRACE_SECONDS` | `120` | Silence grace after test verdict before stopping a hung runner |
| `XCGATE_TEST_TIMEOUT_SECONDS` | `2700` | Hard cap on a test run (`0` disables) |
| `XCGATE_SIM_POOL_DIR` | `<state>/sim-pool` | Override simulator pool lock and metadata directory |
| `XCGATE_SIM_SLOTS` | `2` | Concurrent simulator pool slots |
| `XCGATE_SIM_TIMEOUT_SECONDS` | `900` | Maximum seconds to wait for a simulator slot |
| `XCGATE_SOFT_SWAP_GB` | `6` | Swap usage (GB) that triggers warnings |
| `XCGATE_HARD_SWAP_GB` | `12` | Hot-swap deny cap (GB) when RAM is tight |
| `XCGATE_COLD_SWAP_GB` | `20` | Cold-swap deny cap (GB) when VM pressure is normal or reclaimable RAM is high |
| `XCGATE_MIN_RECLAIMABLE_MB` | `4096` | Reclaimable RAM floor (MB) to classify swap as cold |
| `XCGATE_MAX_SIMS` | `3` | Maximum concurrent iOS simulators + Android emulators |
| `XCGATE_IDLE_MINUTES` | `30` | Idle threshold (minutes) for unleased interactive simulators |
| `XCGATE_POOL_IDLE_MINUTES` | `5` | Idle threshold (minutes) for unleased pool simulators |
| `XCGATE_KEEP_NEWEST` | `0` | Always spare the N most recently active simulators |
| `XCGATE_DD_AGE_DAYS` | `1` | Age threshold (days) for `xcgate clean` DerivedData entries |
| `XCGATE_SIM_AGE_DAYS` | `7` | Age threshold (days) for `xcgate clean` shutdown simulators |
| `XCGATE_ACTIVE_MINUTES` | `360` | Minimum mtime protection window for `xcgate clean` |
| `XCGATE_BYPASS_GATE` | `0` | Set to `1` to skip compile slot queueing |
| `XCGATE_BYPASS_MEMORY` | `0` | Set to `1` to bypass memory pressure checks |

## Implementation notes

- **Hot vs. cold swap:** `MemoryPressureMonitor` reads `kern.memorystatus_vm_pressure_level`, `vm.swapusage`, and `host_statistics64` (`free + inactive + speculative` pages) directly via Darwin syscalls. Parked swap with normal kernel pressure or at least 4 GB of reclaimable RAM uses the cold cap (20 GB) instead of the hot cap (12 GB).
- **Mixed XCTest + Swift Testing watchdog:** When a target mixes XCTest and Swift Testing, XCTest prints `Test Suite 'All tests' passed ... Executed 0 tests` before Swift Testing starts. `TestOutputParser` explicitly ignores zero-test XCTest preambles so the watchdog never kills a running Swift Testing suite.
- **Real simulator activity mtimes:** `SimReaper` checks only `device.plist`, `data/Containers/Bundle/Application`, `.xcgate-heartbeat`, and the pool `released/` marker. It never checks `data/tmp` or `data/Library/Caches`.

## 📄 License

MIT License. Copyright (c) 2026 Anton Bredykhin. See [LICENSE](LICENSE).
