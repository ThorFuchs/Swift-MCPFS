// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Synchronization
import SystemPackage
import Subprocess
import AsyncHTTPClient
import MCPClient
import MCPClientStdio
import MCPStdio
import MCPHTTP
import MCPHTTPClient
import MCPProtocol
import MCPServer
import MCPFilesystem
import MCPFilesystemLinux

/// Qualification only: one fresh, synthetic server per witness. No arbitrary
/// endpoint, user-selected executable, credentials, proxy, redirect or replay.
enum ExternalFixture {
    private enum Mode: String, Sendable {
        case stdio, httpJSON = "http-json", httpSSE = "http-sse"
    }
    private enum Operation: Sendable {
        case selfTest
        case mount(Int32, String)

        init(_ args: [String]) throws {
            if args == ["--self-test"] { self = .selfTest; return }
            guard args.count == 4, args[0] == "--fuse-fd", args[2] == "--tool-helper",
                  let fd = Int32(args[1]), fd >= 3 else { throw LinuxFailure(EINVAL) }
            // Never hand the inherited FUSE device to a spawned STDIO server.
            let flags = fcntl(fd, F_GETFD)
            guard flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else { throw LinuxFailure(errno) }
            self = .mount(fd, args[3])
        }
    }

    private static let principal = VerifiedPrincipal(subject: ScalarText("fixture"),
        issuer: ScalarText("local"), resource: ScalarText("local"), scopes: [])
    private static let sdkJoin = "FS02D_SDK_JOIN closed=true discover=1 toolPages=4 resourcePages=5 skillPages=2 resourceReads=7 reads=3 calls=5 echo=3 text=1 fail=1 denied=0"

    private static func diagnostic(_ line: String) {
        Foundation.FileHandle.standardError.write(Data((line + "\n").utf8))
    }
    private static func serverJoin(_ mode: Mode) -> String {
        "FS02D_EXTERNAL_SERVER_JOIN transport=\(mode.rawValue) active=0 queued=0 requests=0 leases=0 inspections=0 subscriptions=0 bufferedBytes=0 eventBytes=0 reads=3 echo=3 text=1 fail=1 denied=0"
    }

    private static func verifyServer(_ server: Server, _ providers: Providers) async throws {
        let p = await providers.snapshot(), a = await server.activity
        try require(p == ["hello": 2, "binary": 1, "echo": 3, "text": 1, "fail": 1], "exact external provider calls")
        try require(a.active == 0 && a.queued == 0 && a.requests == 0 && a.leases == 0 &&
                    a.inspections == 0 && a.queuedInspections == 0 && a.subscriptions == 0 &&
                    a.bufferedBytes == 0 && a.eventBytes == 0, "external server retained activity")
    }

    static func dispatch(_ args: [String]) async throws -> Bool {
        guard let command = args.first, command == "--external" || command == "--fixture-server" else { return false }
        guard args.count >= 2, let mode = Mode(rawValue: args[1]) else { throw LinuxFailure(EINVAL) }
        if command == "--fixture-server" {
            guard args.count == 2 else { throw LinuxFailure(EINVAL) }
            try await serve(mode)
            return true
        }
        let operation: Operation
        if mode == .stdio {
            operation = try Operation(Array(args.dropFirst(2)))
            try await stdio(operation)
        } else {
            guard args.count >= 5, args[2] == "--port", let port = Int(args[3]), (1...65535).contains(port),
                  let url = URL(string: "http://127.0.0.1:\(port)/mcp") else { throw LinuxFailure(EINVAL) }
            operation = try Operation(Array(args.dropFirst(4)))
            try await http(mode, endpoint: url, operation: operation)
        }
        if case .selfTest = operation { print("FS02D_SDK_SELFTEST_PASS") }
        return true
    }

    /// The *same* catalog, discovery, self-test and FUSE operations as D1/D2.
    private static func drive(_ operation: Operation, client: Client, audit: AuditedTransport) async throws {
        var owned: Int32?
        if case .mount(let fd, _) = operation { owned = fd }
        defer { if let fd = owned { _ = Glibc.close(fd) } }
        let fs = try await makeFixtureFilesystem(client: client, audit: audit)
        do {
            switch operation {
            case .selfTest:
                let view = try await LinuxFilesystemView.create(vfs: fs, uid: getuid(), gid: getgid(),
                    toolScripts: ToolScriptProjection(helperPath: "/opt/mcpfs/bin/mcpfs-invoke"))
                try await selfTest(view)
                await view.shutdown()
            case .mount(let fd, let helper):
                let view = try await LinuxFilesystemView.create(vfs: fs, uid: getuid(), gid: getgid(),
                    toolScripts: ToolScriptProjection(helperPath: helper))
                owned = nil // serveOwned closes even on failure
                let receipt = try await FuseDescriptorDriver.serveOwned(fd, view: view, owner: getuid())
                try require(receipt.negotiated, "external FUSE negotiation")
                print("FS02B_DESCRIPTOR_JOIN negotiated=\(receipt.negotiated) destroyed=\(receipt.destroyed) reads=3 calls=5")
            }
            try verifyFixtureAudit(await audit.snapshot())
        } catch {
            await fs.shutdown()
            throw error
        }
    }

    private final class Diagnostics: Sendable {
        struct State: Sendable {
            var lines: [String] = []
            var overflow = false
            var finished = false
        }
        let state = Mutex(State())
        func append(_ line: String) {
            state.withLock { s in
                guard s.lines.count < 64, line.utf8.count <= 4096 else { s.overflow = true; return }
                s.lines.append(line)
            }
        }
        func end() { state.withLock { $0.finished = true } }
        var snapshot: State { state.withLock { $0 } }
    }

    private static func stdio(_ operation: Operation) async throws {
        let log = Diagnostics()
        // The qualification supervisor admits this exact executable and resource
        // directory. Never resolve a server command from PATH or a shell.
        let executable = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
        try require(executable.hasPrefix("/") && !executable.hasSuffix(" (deleted)"), "fixture executable identity")
        let transport = StdioClientTransport(configuration: .init(executable: .path(FilePath(executable)),
            arguments: ["--fixture-server", Mode.stdio.rawValue], maximumPendingRequests: 8,
            maximumMessageBytes: 1_048_576, standardError: { log.append($0) }))
        let audit = AuditedTransport(transport), client = Client(transport: audit)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { defer { log.end() }; try await transport.run() }
            do {
                let deadline = ContinuousClock.now.advanced(by: .seconds(15))
                while true {
                    let s = log.snapshot
                    try require(!s.overflow && !s.finished, "STDIO child readiness")
                    if s.lines.contains("FS02D_EXTERNAL_READY transport=stdio") { break }
                    try require(ContinuousClock.now < deadline, "STDIO readiness deadline")
                    try await Task.sleep(for: .milliseconds(10))
                }
                try await drive(operation, client: client, audit: audit)
                transport.shutdown() // EOF, no signal on the success path
                try await group.waitForAll() // real child exit and stderr join
                let s = log.snapshot
                try require(s.finished && !s.overflow &&
                    s.lines.filter { $0 == "FS02D_EXTERNAL_READY transport=stdio" }.count == 1 &&
                    s.lines.filter { $0.hasPrefix("FS02D_EXTERNAL_SERVER_JOIN") } == [serverJoin(.stdio)],
                    "STDIO joined server receipt")
                for line in s.lines { print(line) }
                do {
                    _ = try await client.discover()
                    throw FixtureFailure.witness("joined STDIO client accepted discover")
                } catch StdioClientTransportError.notRunning { }
                print("FS02D_EXTERNAL_CLIENT_JOIN transport=stdio postClose=notRunning childJoined=true")
                print(sdkJoin)
            } catch {
                transport.shutdown()
                group.cancelAll()
                throw error
            }
        }
    }

    private static func http(_ mode: Mode, endpoint: URL, operation: Operation) async throws {
        let owner = HTTPClient(configuration: .init(redirectConfiguration: .disallow, proxy: nil))
        let transport = HTTPClientTransport(endpoint: endpoint, client: owner,
            maximumMessageBytes: 1_048_576, timeout: .seconds(10))
        let audit = AuditedTransport(transport), client = Client(transport: audit)
        do { try await drive(operation, client: client, audit: audit) }
        catch {
            let original = error
            do { try await owner.shutdown() }
            catch { throw FixtureFailure.cleanup(original: String(describing: original), cleanup: String(describing: error)) }
            throw original
        }
        try await owner.shutdown()
        // The external server is still listening. Prove refusal by the closed
        // dedicated HTTP client, not by an unreachable server or audit wrapper.
        do {
            _ = try await client.discover()
            throw FixtureFailure.witness("closed HTTP client accepted discover")
        } catch let error as HTTPClientError where error == .alreadyShutdown { }
        print("FS02D_EXTERNAL_CLIENT_JOIN transport=\(mode.rawValue) postClose=alreadyShutdown")
        print(sdkJoin)
    }

    // One supervisor-owned pipe, never a protocol stream. Poll with a finite
    // cancellation interval; EOF is the only accepted shutdown command.
    private static func waitControlEOF() async throws {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while true {
            try Task.checkCancellation()
            descriptor.revents = 0
            let result = Glibc.poll(&descriptor, 1, 0)
            if result < 0 {
                if errno == EINTR { continue }
                throw LinuxFailure(errno)
            }
            if result > 0 {
                try require(descriptor.revents & Int16(POLLIN | POLLHUP) != 0, "invalid control pipe")
                var byte: UInt8 = 0
                let n = Glibc.read(STDIN_FILENO, &byte, 1)
                if n == 0 { return }
                if n < 0 && errno == EINTR { continue }
                throw FixtureFailure.witness("control pipe must end with EOF")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func serve(_ mode: Mode) async throws {
        let providers = Providers(), server = try await makeFixtureServer(providers)
        if mode == .stdio {
            let transport = try StdioTransport(input: .standardInput, output: .standardOutput,
                inputOwnership: .owned, outputOwnership: .owned,
                policy: .init(workers: 4, drainMilliseconds: 1000))
            diagnostic("FS02D_EXTERNAL_READY transport=stdio")
            try await transport.run(server: server, principal: principal, origin: ScalarText("fixture-stdio"))
            try require(transport.statistics.phase == .stopped && transport.statistics.writerBytes == 0, "STDIO server not drained")
        } else {
            let transport = try HTTPTransport(server: server, configuration: .init(
                host: "127.0.0.1", port: 0,
                authority: AuthorityPolicy(authorities: ["127.0.0.1"], origins: [], portPolicy: .boundListener),
                security: .loopbackDevelopment(principal), responseMode: mode == .httpJSON ? .json : .sse,
                connections: 8, ioMilliseconds: 10000, drainMilliseconds: 1000))
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try await transport.run { address in
                        try require(address.host == "127.0.0.1" && !address.tls && (1...65535).contains(address.port), "HTTP bound address")
                        diagnostic("FS02D_EXTERNAL_READY transport=\(mode.rawValue) port=\(address.port)")
                    }
                    return false
                }
                group.addTask { try await waitControlEOF(); return true }
                defer { group.cancelAll() }
                try require(try await group.next() == true, "HTTP server exited before EOF")
                await transport.shutdown()
                try require(try await group.next() == false, "HTTP listener not joined")
            }
            let a = await transport.activity
            try require(a.connections == 0 && a.requests == 0 && a.writeTimeouts == 0, "HTTP transport not drained")
        }
        try await verifyServer(server, providers)
        diagnostic(serverJoin(mode))
    }
}
