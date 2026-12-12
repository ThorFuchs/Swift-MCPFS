// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import MCPFilesystemHost
import MCPFilesystemMountBroker
import MCPFilesystemRuntime

func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
let usage = """
swift-mcpfs-native (experimental P01-B2-B, native qualification required)
  mount --experimental-native ENDPOINT ABSOLUTE_MOUNTPOINT [options]
  mount --experimental-native ABSOLUTE_MOUNTPOINT --server NAME ENDPOINT [options] ...
HTTP(S) only; no executable tools. Both parent and mountpoint must be owner-private 0700.
Use SIGINT/SIGTERM (Ctrl-C) to stop this foreground generation and finalize its own mount.
No standalone path-based unmount, daemon, or release admission.
Use the independent swift-mcpfs check/doctor commands for configuration/preflight.
"""
let args = Array(CommandLine.arguments.dropFirst())
if args == ["--help"] || args == ["help"] { print(usage); exit(0) }
guard args.count >= 4, args[0] == "mount", args[1] == "--experimental-native" else {
    diagnostic("NOT_ADMITTED: experimental foreground mount requires explicit opt-in"); exit(69)
}
let plan: MountPlan
let broker: LinuxMountBroker
do {
    plan = try MountPlan.parse(Array(args.dropFirst(2)))
    try ForegroundStop.install()
    if ForegroundStop.requested { exit(130) }
    broker = try LinuxMountBroker(plan: plan)
} catch let e as PlanError {
    diagnostic("CONFIGURATION_REJECTED: \(e.rawValue)"); exit(64)
} catch let e as MountBrokerError {
    diagnostic("BROKER_PREFLIGHT_HOLD: \(e.rawValue)"); exit(65)
} catch {
    diagnostic("BROKER_PREFLIGHT_HOLD"); exit(65)
}
let worker = Task {
    try await LinuxHTTPMountRuntime.run(plan: plan, credential: { name in
        // The runtime has already selected and validated this environment name.
        // Never forward the process environment to a helper or log a value.
        ProcessInfo.processInfo.environment[name]
    }, mountOwner: { _ in
        let handoff = try await broker.acquire()
        return LinuxMountHandoff(descriptor: handoff.descriptor, finalize: handoff.finalize)
    })
}
let signals = Task {
    while !ForegroundStop.requested {
        do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
    }
    worker.cancel()
}
let outcome = await worker.result
signals.cancel()
await signals.value
let brokerFailure = await broker.failure
if let failure = brokerFailure { diagnostic("BROKER_HOLD: \(failure.rawValue)") }
switch outcome {
case .success(let receipt):
    let clean = receipt.closed == receipt.acquired && receipt.cleanupFailures.isEmpty &&
        (!receipt.prepared || (receipt.retired && receipt.finalized))
    // Fixed categories and counts only; no endpoint, path or underlying error text.
    print("MCPFS_RUNTIME_RECEIPT stop=\(receipt.stop) acquired=\(receipt.acquired) discovered=\(receipt.discovered) prepared=\(receipt.prepared) retired=\(receipt.retired) closed=\(receipt.closed) finalized=\(receipt.finalized) cleanupFailures=\(receipt.cleanupFailures.count)")
    if receipt.cleanCompletion { exit(0) }
    if receipt.stop == .cancelled && clean && brokerFailure == nil { exit(130) }
    exit(74)
case .failure:
    diagnostic("RUNTIME_ADMISSION_HOLD"); exit(65)
}
