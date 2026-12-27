# xcgate

Kernel-locked Xcode build queue, exclusive iOS Simulator lease pool, and macOS memory pressure gate for shared Apple Silicon Macs. Written in pure Swift 6 with zero external dependencies.

## The problem

When 3 or more parallel coding sessions run `xcodebuild` and boot iOS Simulators on a 24 GB Mac, three things break at once:

1. Multiple `swift-frontend` trees spawn concurrently, exhausting physical RAM and pushing macOS into swap thrash where every session stalls.
2. Sessions step on the same simulator UDID or exceed the 3-device memory budget, causing random CoreSimulator timeouts and `0x8BADF00D` watchdogs.
3. Naive swap-percentage monitors trigger false alarms because macOS grows swap files dynamically on demand (a 14 GB swap file with 13.5 GB used looks like "96% full" even when 6 GB of RAM is reclaimable and kernel pressure is normal).

`xcgate` fixes this with native Darwin syscalls (`kern.memorystatus_vm_pressure_level`, `vm.swapusage`, `host_statistics64`), hot vs. cold swap thresholds, kernel `flock` locks, and idle simulator reaping.

## Install

Build from source with Swift 6 (macOS 14+):

```bash
git clone https://github.com/abredykhin/xcgate.git
cd xcgate
swift build -c release
cp .build/release/xcgate /usr/local/bin/xcgate
```

## Usage

Check live host memory pressure and simulator budget:

```bash
xcgate doctor
```

Example output:

```text
xcgate 0.1.0-dev
State directory:    /tmp/xcgate
VM pressure:        level 1 (normal)
Swap used:          4.18 GB (soft 6 GB, hard 20 GB [cold-swap cap])
Reclaimable RAM:    6412 MB
Running devices:    1/3 (iOS sims: 1, Android emus: 0)
Build gate:         allow
Simulator gate:     allow
```

Pass `--json` for machine-readable output:

```bash
xcgate doctor --json
```

## Configuration

| Variable | Default | Description |
| --- | --- | --- |
| `XCGATE_STATE_DIR` | `/tmp/xcgate` | Root directory for lock files and queue state |
| `XCGATE_SOFT_SWAP_GB` | `6` | Swap threshold (GB) that triggers warnings |
| `XCGATE_HARD_SWAP_GB` | `12` | Hot-swap deny threshold (GB) when RAM is tight |
| `XCGATE_COLD_SWAP_GB` | `20` | Cold-swap deny threshold (GB) when VM pressure is normal or reclaimable RAM is high |
| `XCGATE_MIN_RECLAIMABLE_MB` | `4096` | Minimum reclaimable RAM (MB) to treat swap as cold |
| `XCGATE_MAX_SIMS` | `3` | Maximum concurrent iOS simulators + Android emulators |
| `XCGATE_BYPASS_MEMORY` | `0` | Set to `1` to bypass memory pressure checks |

## License

MIT License. See [LICENSE](LICENSE).
