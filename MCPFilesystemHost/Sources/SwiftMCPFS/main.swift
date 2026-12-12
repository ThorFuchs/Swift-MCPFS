// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCPFilesystemHost
#if os(Linux)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

let usage = """
swift-mcpfs (experimental P01-A)
  check <http(s)://endpoint> <absolute-mountpoint> [options]
  check stdio:// <absolute-mountpoint> [options] -- /absolute/program [args...]
  check <absolute-mountpoint> --server NAME ENDPOINT [options] [--command /absolute/program args...] ...
Options (per server): --resources --skills --tools --execute-tools
  --allow-tool NAME (repeatable; requires --tools and --execute-tools)
  --bearer-token-env NAME (HTTPS only; never read by check)
Check validates configuration syntax and policy only; no mount or connection is attempted.
mount, unmount, doctor, invoke and search are not yet admitted in this executable.
"""
let args = Array(CommandLine.arguments.dropFirst())
if args == ["--help"] || args == ["help"] { print(usage); exit(0) }
guard let command = args.first else { diagnostic(usage); exit(64) }
guard command == "check" else {
    if ["mount", "unmount", "doctor", "invoke", "search"].contains(command) {
        diagnostic("NOT_ADMITTED: runtime command unavailable in P01-A"); exit(69)
    }
    diagnostic("INVALID_COMMAND"); exit(64)
}
do {
    let plan = try MountPlan.parse(Array(args.dropFirst()))
    print("CONFIGURATION_VALID: \(plan.servers.count) server(s); runtime admission NOT_RUN")
} catch let error as PlanError {
    diagnostic("CONFIGURATION_REJECTED: \(error.rawValue)"); exit(64)
} catch {
    diagnostic("CONFIGURATION_REJECTED"); exit(64)
}
