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
swift-mcpfs (experimental P01-B1)
  check <http(s)://endpoint> <absolute-mountpoint> [options]
  check stdio:// <absolute-mountpoint> [options] -- /absolute/program [args...]
  check <absolute-mountpoint> --server NAME ENDPOINT [options] [--command /absolute/program args...] ...
Options (per server): --resources --skills --tools --execute-tools
  --allow-tool NAME (repeatable; requires --tools and --execute-tools)
  --bearer-token-env NAME (HTTPS only; never read by check)
Check validates configuration syntax and policy only; no mount or connection is attempted.
doctor uses the same arguments; on Linux it additionally checks a private, empty mountpoint.
No actual mount/device/transport admission is performed.
mount, unmount, invoke and search are not yet admitted in this executable.
"""
let args = Array(CommandLine.arguments.dropFirst())
if args == ["--help"] || args == ["help"] { print(usage); exit(0) }
guard let command = args.first else { diagnostic(usage); exit(64) }
guard command == "check" || command == "doctor" else {
    if ["mount", "unmount", "invoke", "search"].contains(command) {
        diagnostic("NOT_ADMITTED: runtime command unavailable in P01-B1"); exit(69)
    }
    diagnostic("INVALID_COMMAND"); exit(64)
}
do {
    let plan = try MountPlan.parse(Array(args.dropFirst()))
    if command == "doctor" {
        #if os(Linux)
        do {
            let lease = try LinuxMountpointLease(plan: plan)
            try lease.verifyCurrentPath()
            print("MOUNTPOINT_PREFLIGHT_VALID: private empty directory; runtime admission NOT_RUN")
        } catch let error as MountpointError {
            diagnostic("MOUNTPOINT_REJECTED: \(error.rawValue)"); exit(65)
        }
        #else
        diagnostic("NOT_ADMITTED: mountpoint doctor is Linux-only"); exit(69)
        #endif
    } else {
        print("CONFIGURATION_VALID: \(plan.servers.count) server(s); runtime admission NOT_RUN")
    }
} catch let error as PlanError {
    diagnostic("CONFIGURATION_REJECTED: \(error.rawValue)"); exit(64)
} catch {
    diagnostic("CONFIGURATION_REJECTED"); exit(64)
}
