import Darwin
import Foundation
import XCGateCore

private func printUsage() {
    let usage = """
    xcgate \(XCGateVersion.current) - Xcode build and simulator resource gate for shared Macs

    USAGE:
      xcgate doctor [--json]               Inspect live VM pressure, swap, and device budget
      xcgate build [--] <xcodebuild-args>  Run xcodebuild inside the FIFO compile queue
      xcgate test [--] <xcodebuild-args>   Split test into gated build-for-testing + watched test run
      xcgate sim run [opts] -- <cmd...>    Lease an exclusive simulator slot (exports SIM_ID, SIM_SLOT)
      xcgate sim status                    Show active simulator leases and booted devices
      xcgate sim is-leased <udid>          Exit 0 if UDID holds an active kernel lease, else 1
      xcgate status                        Show combined build gate and simulator pool status
      xcgate reap [--apply] [--aggressive] Shut down unleased idle simulators (dry-run by default)
      xcgate clean [--apply]               Reclaim stale DerivedData and dead simulators (dry-run by default)
      xcgate hook                          PreToolUse JSON gate on stdin (exits 0 with allow/warn/deny JSON)
      xcgate --version                     Print version
      xcgate --help                        Show this help

    SIM RUN OPTIONS:
      --type <name>         Preferred device type (e.g. "iPhone 17 Pro", "iPad Pro 13-inch")
      --name <sim-name>     Reuse or create a specific named simulator
      --udid <udid>         Lease a specific existing simulator UDID
      --clean               Erase simulator before booting
      --no-boot             Skip booting before running command
      --keep-booted         Leave simulator booted on exit
      --shutdown-on-exit    Always shut down on exit, even for an already-booted --udid
      --timeout <seconds>   Maximum queue wait time
    """
    print(usage)
}

private func stripLeadingSeparator(_ args: [String]) -> [String] {
    if args.first == "--" {
        return Array(args.dropFirst())
    }
    return args
}

private func parseSimRunOptions(_ args: [String]) -> SimRunOptions? {
    var requestedType: String?
    var requestedName: String?
    var requestedUDID: String?
    var clean = false
    var boot = true
    var keepBooted = false
    var forceShutdown = false
    var timeoutOverride: TimeInterval?
    var command: [String] = []

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--type":
            guard i + 1 < args.count else {
                fputs("xcgate sim run: --type requires a value\n", stderr)
                return nil
            }
            requestedType = args[i + 1]
            i += 2
        case "--name":
            guard i + 1 < args.count else {
                fputs("xcgate sim run: --name requires a value\n", stderr)
                return nil
            }
            requestedName = args[i + 1]
            i += 2
        case "--udid":
            guard i + 1 < args.count else {
                fputs("xcgate sim run: --udid requires a value\n", stderr)
                return nil
            }
            requestedUDID = args[i + 1]
            i += 2
        case "--timeout":
            guard i + 1 < args.count, let secs = TimeInterval(args[i + 1]), secs >= 0 else {
                fputs("xcgate sim run: --timeout requires a non-negative number\n", stderr)
                return nil
            }
            timeoutOverride = secs
            i += 2
        case "--clean":
            clean = true
            i += 1
        case "--no-boot":
            boot = false
            i += 1
        case "--keep-booted":
            keepBooted = true
            i += 1
        case "--shutdown-on-exit":
            forceShutdown = true
            i += 1
        case "--":
            command = Array(args[(i + 1)...])
            i = args.count
        default:
            fputs("xcgate sim run: unknown option '\(arg)' (pass -- before the command)\n", stderr)
            return nil
        }
    }

    guard !command.isEmpty else {
        fputs("xcgate sim run: missing command after --\n", stderr)
        return nil
    }

    return SimRunOptions(
        requestedType: requestedType,
        requestedName: requestedName,
        requestedUDID: requestedUDID,
        clean: clean,
        boot: boot,
        keepBooted: keepBooted,
        forceShutdown: forceShutdown,
        timeoutOverride: timeoutOverride,
        command: command
    )
}

let args = Array(CommandLine.arguments.dropFirst())
guard let subcommand = args.first else {
    printUsage()
    exit(0)
}

switch subcommand {
case "-h", "--help", "help":
    printUsage()
    exit(0)

case "-v", "--version", "version":
    print(XCGateVersion.current)
    exit(0)

case "doctor":
    let wantJSON = args.dropFirst().contains("--json")
    let report = DoctorReport.generate()
    if wantJSON {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    } else {
        print(report.formattedText())
    }
    exit(0)

case "build":
    let passThrough = stripLeadingSeparator(Array(args.dropFirst()))
    let gate = BuildGate()
    let normalized = BuildGate.normalizedArgs(passThrough, defaultAction: .build)
    exit(gate.run(args: normalized))

case "test":
    let passThrough = stripLeadingSeparator(Array(args.dropFirst()))
    let gate = BuildGate()
    let normalized = BuildGate.normalizedArgs(passThrough, defaultAction: .test)
    exit(gate.run(args: normalized))

case "sim":
    let simArgs = Array(args.dropFirst())
    guard let simSub = simArgs.first else {
        fputs("xcgate sim: expected 'run', 'status', or 'is-leased'\n", stderr)
        exit(64)
    }
    let pool = SimLeasePool()
    switch simSub {
    case "status":
        print(pool.status().formattedText())
        exit(0)
    case "is-leased":
        guard simArgs.count >= 2 else {
            fputs("usage: xcgate sim is-leased <udid>\n", stderr)
            exit(64)
        }
        exit(pool.isLeased(udid: simArgs[1]) ? 0 : 1)
    case "run":
        guard let opts = parseSimRunOptions(Array(simArgs.dropFirst())) else {
            exit(64)
        }
        exit(pool.run(options: opts))
    default:
        fputs("xcgate sim: unknown subcommand '\(simSub)'\n", stderr)
        exit(64)
    }

case "status":
    let buildGate = BuildGate()
    let simPool = SimLeasePool()
    print(buildGate.status().formattedText())
    print("")
    print(simPool.status().formattedText())
    exit(0)

case "reap":
    var config = SimReaperConfig.fromEnvironment()
    let rest = Array(args.dropFirst())
    var i = 0
    while i < rest.count {
        switch rest[i] {
        case "--apply":
            config.apply = true
            i += 1
        case "--aggressive":
            config.aggressive = true
            i += 1
        case "--idle-minutes":
            guard i + 1 < rest.count, let mins = Int(rest[i + 1]), mins >= 0 else {
                fputs("xcgate reap: --idle-minutes requires a non-negative integer\n", stderr)
                exit(64)
            }
            config.idleMinutes = mins
            i += 2
        case "--keep-newest":
            guard i + 1 < rest.count, let count = Int(rest[i + 1]), count >= 0 else {
                fputs("xcgate reap: --keep-newest requires a non-negative integer\n", stderr)
                exit(64)
            }
            config.keepNewest = count
            i += 2
        default:
            fputs("xcgate reap: unknown option '\(rest[i])'\n", stderr)
            exit(64)
        }
    }
    let report = SimReaper(config: config).reap()
    print(report.formattedText())
    exit(0)

case "clean":
    var config = DiskCleanerConfig.fromEnvironment()
    let rest = Array(args.dropFirst())
    var i = 0
    while i < rest.count {
        switch rest[i] {
        case "--apply":
            config.apply = true
            i += 1
        case "--dd-age-days":
            guard i + 1 < rest.count, let days = Int(rest[i + 1]), days >= 0 else {
                fputs("xcgate clean: --dd-age-days requires a non-negative integer\n", stderr)
                exit(64)
            }
            config.derivedDataAgeDays = days
            i += 2
        case "--sim-age-days":
            guard i + 1 < rest.count, let days = Int(rest[i + 1]), days >= 0 else {
                fputs("xcgate clean: --sim-age-days requires a non-negative integer\n", stderr)
                exit(64)
            }
            config.simAgeDays = days
            i += 2
        default:
            fputs("xcgate clean: unknown option '\(rest[i])'\n", stderr)
            exit(64)
        }
    }
    let report = DiskCleaner(config: config).clean()
    print(report.formattedText())
    exit(0)

case "hook":
    if isatty(STDIN_FILENO) != 0 {
        fputs("xcgate hook: expects PreToolUse JSON on stdin (or run `xcgate doctor`)\n", stderr)
        exit(0)
    }
    let inputData = FileHandle.standardInput.readDataToEndOfFile()
    if let jsonOut = HookMode.evaluate(stdinData: inputData) {
        print(jsonOut)
    }
    exit(0)

default:
    fputs("xcgate: unknown subcommand '\(subcommand)' (run `xcgate --help`)\n", stderr)
    exit(64)
}
