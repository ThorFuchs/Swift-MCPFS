// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import MCPFilesystemHost
import MCPFilesystemLinux
import MCPFilesystemMountBroker
import MCPFilesystemRuntime

func diagnostic(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

enum NativeCommandError: Error { case outputLimit }

func jsonOutput<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    var bytes = try encoder.encode(value)
    guard bytes.count < 4_194_304 else { throw NativeCommandError.outputLimit }
    bytes.append(10)
    try FileHandle.standardOutput.write(contentsOf: bytes)
}

// Metadata commands use the already-mounted catalog. They never create a
// transport, read a credential, fetch resource contents or dispatch a tool.
// Only an explicit invoke action reaches the existing single-RUN ioctl owner.
func mountedCommand(_ action: CLIAction) -> Never {
    do {
        switch action {
        case .invoke(let request):
            let input = try request.input.arguments { count in
                try FileHandle.standardInput.read(upToCount: count)
            }
            let result = try ToolCommand.invoke(path: request.path, arguments: input)
            try FileHandle.standardOutput.write(contentsOf: result.stdout)
            exit(result.exitCode)
        case .inspect(let path):
            try jsonOutput(try MountedCatalog.inspect(path: path))
        case .search(let request):
            let kinds: Set<MountedEntry.Kind>
            switch request.kind {
            case .resource: kinds = [.resource]
            case .tool: kinds = [.tool]
            case .skill: kinds = [.skill]
            case nil: kinds = [.resource, .tool, .skill]
            }
            try jsonOutput(try MountedCatalog.search(root: request.mountpoint, query: request.query,
                kinds: kinds, limit: request.limit))
        case .toolHelp(let path):
            let bytes = try MountedCatalog.toolHelp(path: path)
            try FileHandle.standardOutput.write(contentsOf: bytes)
            if bytes.last != 10 { try FileHandle.standardOutput.write(contentsOf: Data([10])) }
        default:
            diagnostic("INVALID_COMMAND"); exit(64)
        }
        exit(0)
    } catch let error as InvocationInputError {
        diagnostic("INVOCATION_INPUT_REJECTED: \(error.rawValue)"); exit(64)
    } catch let error as ToolCommandFailure {
        // The helper error enum contains only fixed categories and numeric
        // errno/command values, never arguments or remote payloads.
        diagnostic("INVOCATION_FAILED: \(error). No automatic retry; a submitted RUN may have executed.")
        exit(2)
    } catch {
        if case .invoke = action {
            diagnostic("INVOCATION_FAILED: local I/O rejected. No automatic retry; a submitted RUN may have executed.")
            exit(2)
        }
        diagnostic("MOUNTED_COMMAND_FAILED: local metadata or I/O rejected"); exit(74)
    }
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
    case .invoke, .search, .inspect, .toolHelp: mountedCommand(action)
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
