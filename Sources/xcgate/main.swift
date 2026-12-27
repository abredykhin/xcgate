import Foundation
import XCGateCore

private func printUsage() {
    let usage = """
    xcgate \(XCGateVersion.current) - Xcode build and simulator resource gate for shared Macs

    USAGE:
      xcgate doctor [--json]     Inspect live VM pressure, swap, and device budget
      xcgate --version           Print version
      xcgate --help              Show this help
    """
    print(usage)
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

default:
    fputs("xcgate: unknown subcommand '\(subcommand)' (run `xcgate --help`)\n", stderr)
    exit(64)
}
