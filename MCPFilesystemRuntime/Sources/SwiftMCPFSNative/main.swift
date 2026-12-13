// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import MCPFilesystemHost
import MCPFilesystemMountBroker
import MCPFilesystemRuntime

func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
let plan: MountPlan
let broker: LinuxMountBroker
do {
    let action = try CommandSurface.parse(Array(CommandLine.arguments.dropFirst()), profile: .native)
    switch action {
    case .help(let topic): print(CommandSurface.usage(profile: .native, topic: topic)); exit(0)
    case .check(let checked): print(CommandSurface.checkReceipt(checked)); exit(0)
    case .doctor(let checked):
        // Construct the exact broker preflight, not a second admission engine.
        // No signal handler, credentials, client, helper spawn or mount.
        _ = try LinuxMountBroker(plan: checked)
        print("BROKER_PREFLIGHT_VALID: owner-private path, namespace, helper and device; runtime admission NOT_RUN")
        exit(0)
    case .mount(let requested): plan = requested
    }
    try ForegroundStop.install()
    if ForegroundStop.requested { exit(130) }
    broker = try LinuxMountBroker(plan: plan)
} catch let error as CLIError {
    let (code, message) = CommandSurface.rejection(error, profile: .native)
    diagnostic(message); exit(code)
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
