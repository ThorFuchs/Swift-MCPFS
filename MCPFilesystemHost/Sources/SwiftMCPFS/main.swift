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

do {
    let action = try CommandSurface.parse(Array(CommandLine.arguments.dropFirst()), profile: .portable)
    switch action {
    case .help(let topic): print(CommandSurface.usage(profile: .portable, topic: topic))
    case .check(let plan): print(CommandSurface.checkReceipt(plan))
    case .doctor(let plan):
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
    case .mount, .invoke, .search, .inspect, .toolHelp: throw CLIError.unavailable
    }
} catch let error as CLIError {
    let (code, message) = CommandSurface.rejection(error, profile: .portable)
    diagnostic(message); exit(code)
} catch {
    diagnostic("CONFIGURATION_REJECTED"); exit(64)
}
