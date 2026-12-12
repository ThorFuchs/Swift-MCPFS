// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Synchronization
import SystemPackage
import Subprocess
import AsyncHTTPClient
import JSON
import MCPClient
import MCPClientStdio
import MCPStdio
import MCPHTTP
import MCPHTTPClient
import MCPProtocol
import MCPServer
import MCPInProcess
import MCPFilesystem
import MCPFilesystemSDK
import MCPFilesystemLinux

/// Fault-injection fixture only. No user tools, arbitrary endpoint or signals to
/// external processes. The supervisor owns a private directory and socketpair.
enum LifecycleFixture {
    enum Mode: String, Sendable { case inprocess, stdio, httpJSON = "http-json", httpSSE = "http-sse" }
    enum Fault: String, Sendable { case interrupt, loss, eof }
    struct Plan: Sendable {
        let mode: Mode, fault: Fault, directory: URL
        init(_ mode: String, _ fault: String, _ path: String) throws {
            guard let m = Mode(rawValue: mode), let f = Fault(rawValue: fault), path.hasPrefix("/") else { throw LinuxFailure(EINVAL) }
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw LinuxFailure(EACCES) }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try require(url.resolvingSymlinksInPath().path == url.standardizedFileURL.path, "D5 private directory")
            self.mode = m; self.fault = f; directory = url
        }
        func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
        func write(_ name: String, _ text: String) throws {
            try Data((text + "\n").utf8).write(to: file(name), options: .withoutOverwriting)
        }
        var lose: Bool { FileManager.default.fileExists(atPath: file("lose").path) }
        func verifyGate() throws {
            try require(try Data(contentsOf: file("lose")) == Data("lose\n".utf8), "D5 loss gate bytes")
        }
    }
    private static let principal = VerifiedPrincipal(subject: ScalarText("fixture"), issuer: ScalarText("local"),
        resource: ScalarText("local"), scopes: [])
    private static func diagnostic(_ text: String) {
        Foundation.FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    /// A synthetic committed effect, written before the response is possible.
    /// A second invocation writes a second numbered entry and fails. Neither a
    /// failed reply nor cancellation can undo entry-1.
    private actor Effect {
        let plan: Plan
        private var entries = 0
        private var terminal: String? = nil
        init(_ plan: Plan) { self.plan = plan }
        func run(_ context: RequestContext) async throws -> JSON {
            entries += 1
            try plan.write("entry-\(entries)", "D5_EFFECT_ENTRY mode=\(plan.mode.rawValue) fault=\(plan.fault.rawValue) pid=\(getpid())")
            try require(entries == 1, "D5 duplicate provider entry")
            do {
                let deadline = ContinuousClock.now.advanced(by: .seconds(15))
                while true {
                    try context.checkCancellation()
                    if plan.fault == .loss && plan.mode != .inprocess && plan.lose {
                        try plan.verifyGate()
                        try plan.write("terminal", "crash")
                        // Deliberate abrupt exit in THIS synthetic server process.
                        // The client must observe loss; the supervisor reaps us.
                        Glibc._exit(73)
                    }
                    try require(ContinuousClock.now < deadline, "D5 provider watchdog")
                    try await Task.sleep(for: .milliseconds(5))
                }
            } catch is CancellationError {
                terminal = "cancelled"; try plan.write("terminal", "cancelled")
                throw CancellationError()
            } catch {
                terminal = "unexpected"; try plan.write("terminal", "unexpected")
                throw error
            }
        }
        func verify() throws {
            try require(entries == 1 && terminal == "cancelled", "D5 provider did not cancel exactly once")
        }
    }

    private static func makeServer(_ effect: Effect) async throws -> Server {
        let definition = try WireCodec.parse(Array(#"{"name":"effect","inputSchema":{"type":"object"}}"#.utf8), limits: .balanced).result
        let tool = ToolRegistration(definition: definition) { input, context in
            guard case .value(let value) = input,
                  try value.objectValue?["witness"]?.numberValue?.integer(as: Int64.self) == 9_007_199_254_740_993 else { throw CoreFailure.invalidInput }
            return try await effect.run(context)
        }
        return try await Server.make(info: WireCodec.parse(Array(#"{"name":"mcpfs-lifecycle-fixture","version":"1"}"#.utf8), limits: .balanced).result,
            catalog: ServerCatalog(tools: [tool]),
            cursors: CursorProtector(keys: [.init(identifier: ScalarText("fixture"), material: Data(repeating: 1, count: 32))],
                active: ScalarText("fixture"), clock: { 1000 }), configuration: ServerConfiguration(pageEntries: 1, deadlineMilliseconds: 20_000))
    }
    private static func drained(_ server: Server, _ effect: Effect, _ plan: Plan) async throws {
        try await effect.verify()
        let a = await server.activity
        try require(a.active == 0 && a.queued == 0 && a.requests == 0 && a.leases == 0 &&
                    a.inspections == 0 && a.queuedInspections == 0 && a.subscriptions == 0 &&
                    a.bufferedBytes == 0 && a.eventBytes == 0, "D5 retained server activity")
        diagnostic("FS02D5_SERVER_JOIN mode=\(plan.mode.rawValue) fault=\(plan.fault.rawValue) entries=1 cancelled=1 active=0 queued=0 requests=0 leases=0 inspections=0 queuedInspections=0 subscriptions=0 bufferedBytes=0 eventBytes=0")
    }

    private actor Audit: ClientTransport {
        let base: any ClientTransport
        nonisolated let mirrorsToolParameters: Bool
        var methods: [String: Int] = [:], finished = 0, toolFrames = 0
        var outcome = "none"
        init(_ base: any ClientTransport) { self.base = base; mirrorsToolParameters = base.mirrorsToolParameters }
        func received() { toolFrames += 1 }
        func exchange(_ request: OutgoingRequest, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
            try require(methods.values.reduce(0, +) < 8, "D5 exchange bound")
            methods[request.method, default: 0] += 1
            let tool = request.method == "tools/call"
            if tool { try require(request.name == "effect" && outcome == "none", "D5 exact tool identity"); outcome = "active" }
            defer { finished += 1 }
            do {
                try await base.exchange(request) { bytes in
                    if tool { await self.received() }
                    try await receive(bytes)
                }
                if tool { outcome = "returned" }
            } catch {
                if tool { outcome = "threw" }
                throw error
            }
        }
        func verify(_ plan: Plan) throws {
            try require(methods == ["server/discover": 1, "tools/list": 1, "tools/call": 1] && finished == 3,
                        "D5 exact request count and join")
            try require(outcome == "threw" || (plan.fault != .loss && outcome == "returned"), "D5 lost-response outcome")
            if plan.fault == .loss && plan.mode != .inprocess { try require(toolFrames == 0, "D5 unexpected response before peer loss") }
            print("FS02D5_AUDIT mode=\(plan.mode.rawValue) fault=\(plan.fault.rawValue) discover=1 toolPages=1 calls=1 finished=3 outcome=\(outcome) toolFrames=\(toolFrames)")
        }
    }

    static func dispatch(_ args: [String]) async throws -> Bool {
        guard let command = args.first, command == "--d5-client" || command == "--d5-server" else { return false }
        guard args.count >= 4 else { throw LinuxFailure(EINVAL) }
        let plan = try Plan(args[1], args[2], args[3])
        if command == "--d5-server" {
            guard args.count == 4, plan.mode != .inprocess else { throw LinuxFailure(EINVAL) }
            try await serve(plan); return true
        }
        guard let fd = args.count >= 5 ? Int32(args[4]) : nil, fd >= 3 else { throw LinuxFailure(EINVAL) }
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else { throw LinuxFailure(errno) }
        switch plan.mode {
        case .inprocess:
            guard args.count == 5 else { throw LinuxFailure(EINVAL) }
            try await inprocess(plan, fd)
        case .stdio:
            guard args.count == 5 else { throw LinuxFailure(EINVAL) }
            try await stdio(plan, fd)
        case .httpJSON, .httpSSE:
            guard args.count == 6, let port = Int(args[5]), (1...65535).contains(port),
                  let url = URL(string: "http://127.0.0.1:\(port)/mcp") else { throw LinuxFailure(EINVAL) }
            try await http(plan, fd, url)
        }
        print("FS02D5_CLIENT_PASS mode=\(plan.mode.rawValue) fault=\(plan.fault.rawValue)")
        return true
    }

    private static func drive(_ plan: Plan, _ fd: Int32, _ client: Client, _ audit: Audit) async throws {
        var transferred = false
        defer { if !transferred { _ = Glibc.close(fd) } }
        let mount = try await SDKFilesystemBackend.discover(name: "fixture", client: client,
            policy: .init(tools: true, allowedTools: [Data("effect".utf8)]))
        try require(mount.items.count == 1 && mount.items.first?.key == "effect", "D5 exact catalog")
        let fs = try VirtualFilesystem(mounts: [mount], layout: .merged, hashing: .sdkSHA256)
        let view = try await LinuxFilesystemView.create(vfs: fs, uid: getuid(), gid: getgid())
        transferred = true
        let receipt = try await FuseDescriptorDriver.serveOwned(fd, view: view, owner: getuid(), channel: .testSocket)
        try require(receipt.negotiated && receipt.destroyed == (plan.fault != .eof), "D5 descriptor termination")
        do { _ = try await view.attributes(1); throw FixtureFailure.witness("D5 view remained live") }
        catch let error as LinuxFailure where error.errno == ENODEV { }
        try await audit.verify(plan)
        print("FS02D5_DESCRIPTOR_JOIN mode=\(plan.mode.rawValue) fault=\(plan.fault.rawValue) negotiated=true destroyed=\(receipt.destroyed) viewClosed=true")
    }
    private static func closeOnGate(_ plan: Plan, _ session: InProcessSession) async throws {
        guard plan.fault == .loss else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !plan.lose {
            try require(ContinuousClock.now < deadline, "D5 close gate deadline")
            try await Task.sleep(for: .milliseconds(5))
        }
        try plan.verifyGate()
        try await session.close()
    }
    private static func inprocess(_ plan: Plan, _ fd: Int32) async throws {
        let effect = Effect(plan), server = try await makeServer(effect)
        let session = try InProcessSession(server: server, principal: principal)
        let audit = Audit(session), client = Client(transport: audit)
        do {
            async let close: Void = closeOnGate(plan, session)
            try await drive(plan, fd, client, audit)
            try await close
        } catch {
            let original = error
            do { try await session.close() } catch { throw FixtureFailure.cleanup(original: String(describing: original), cleanup: String(describing: error)) }
            throw original
        }
        try await session.close()
        try await drained(server, effect, plan)
        do { _ = try await client.discover(); throw FixtureFailure.witness("D5 closed session accepted discover") }
        catch InProcessSession.Failure.closed { }
        print("FS02D5_CLIENT_JOIN mode=inprocess postClose=closed")
    }

    private final class Diagnostics: Sendable {
        struct State: Sendable { var lines: [String] = []; var overflow = false; var ended = false }
        let state = Mutex(State())
        func append(_ text: String) { state.withLock { s in
            guard s.lines.count < 64, text.utf8.count <= 4096 else { s.overflow = true; return }
            s.lines.append(text)
        } }
        func end() { state.withLock { $0.ended = true } }
        var snapshot: State { state.withLock { $0 } }
    }
    private static func stdio(_ plan: Plan, _ fd: Int32) async throws {
        let log = Diagnostics(), executable = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
        try require(executable.hasPrefix("/") && !executable.hasSuffix(" (deleted)"), "D5 executable identity")
        let transport = StdioClientTransport(configuration: .init(executable: .path(FilePath(executable)),
            arguments: ["--d5-server", plan.mode.rawValue, plan.fault.rawValue, plan.directory.path],
            maximumPendingRequests: 8, maximumMessageBytes: 1_048_576, standardError: { log.append($0) }))
        let audit = Audit(transport), client = Client(transport: audit)
        try await withThrowingTaskGroup(of: Int.self) { group in
            group.addTask {
                defer { log.end() }
                do { try await transport.run(); return 0 }
                catch StdioClientTransportError.unsuccessfulTermination(.exited(73)) { return 73 }
            }
            do {
                let deadline = ContinuousClock.now.advanced(by: .seconds(15))
                while true {
                    let s = log.snapshot
                    try require(!s.overflow && !s.ended && ContinuousClock.now < deadline, "D5 STDIO readiness")
                    if s.lines.contains("FS02D5_READY mode=stdio") { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                try await drive(plan, fd, client, audit)
                transport.shutdown()
                let status = try await group.next()
                try require(status == (plan.fault == .loss ? 73 : 0), "D5 exact STDIO child exit")
                try await group.waitForAll()
                let s = log.snapshot
                try require(s.ended && !s.overflow && s.lines.filter { $0 == "FS02D5_READY mode=stdio" }.count == 1, "D5 child diagnostic join")
                for line in s.lines { print(line) }
                do { _ = try await client.discover(); throw FixtureFailure.witness("D5 joined child accepted discover") }
                catch StdioClientTransportError.notRunning { }
                print("FS02D5_CLIENT_JOIN mode=stdio postClose=notRunning childExit=\(status!)")
            } catch { transport.shutdown(); group.cancelAll(); throw error }
        }
    }
    private static func http(_ plan: Plan, _ fd: Int32, _ endpoint: URL) async throws {
        let owner = HTTPClient(configuration: .init(redirectConfiguration: .disallow, proxy: nil))
        let audit = Audit(HTTPClientTransport(endpoint: endpoint, client: owner, maximumMessageBytes: 1_048_576, timeout: .seconds(10)))
        let client = Client(transport: audit)
        do { try await drive(plan, fd, client, audit) }
        catch {
            let original = error
            do { try await owner.shutdown() } catch { throw FixtureFailure.cleanup(original: String(describing: original), cleanup: String(describing: error)) }
            throw original
        }
        try await owner.shutdown()
        do { _ = try await client.discover(); throw FixtureFailure.witness("D5 closed HTTP client accepted discover") }
        catch let error as HTTPClientError where error == .alreadyShutdown { }
        print("FS02D5_CLIENT_JOIN mode=\(plan.mode.rawValue) postClose=alreadyShutdown")
    }

    private static func waitControlEOF() async throws {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while true {
            try Task.checkCancellation()
            descriptor.revents = 0
            let result = Glibc.poll(&descriptor, 1, 0)
            if result < 0 { if errno == EINTR { continue }; throw LinuxFailure(errno) }
            if result > 0 {
                try require(descriptor.revents & Int16(POLLIN | POLLHUP) != 0, "D5 invalid control pipe")
                var byte: UInt8 = 0
                let n = Glibc.read(STDIN_FILENO, &byte, 1)
                if n == 0 { return }
                if n < 0 && errno == EINTR { continue }
                throw FixtureFailure.witness("D5 control pipe must end with EOF")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private static func serve(_ plan: Plan) async throws {
        let effect = Effect(plan), server = try await makeServer(effect)
        if plan.mode == .stdio {
            let transport = try StdioTransport(input: .standardInput, output: .standardOutput, inputOwnership: .owned,
                outputOwnership: .owned, policy: .init(workers: 4, drainMilliseconds: 1000))
            diagnostic("FS02D5_READY mode=stdio")
            try await transport.run(server: server, principal: principal, origin: ScalarText("fixture-stdio"))
            try require(transport.statistics.phase == .stopped && transport.statistics.writerBytes == 0, "D5 STDIO not drained")
        } else {
            let transport = try HTTPTransport(server: server, configuration: .init(host: "127.0.0.1", port: 0,
                authority: AuthorityPolicy(authorities: ["127.0.0.1"], origins: [], portPolicy: .boundListener),
                security: .loopbackDevelopment(principal), responseMode: plan.mode == .httpJSON ? .json : .sse,
                connections: 8, ioMilliseconds: 10000, drainMilliseconds: 1000))
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try await transport.run { address in
                        try require(address.host == "127.0.0.1" && !address.tls && (1...65535).contains(address.port), "D5 loopback bound")
                        diagnostic("FS02D5_READY mode=\(plan.mode.rawValue) port=\(address.port)")
                    }
                    return false
                }
                group.addTask { try await waitControlEOF(); return true }
                defer { group.cancelAll() }
                try require(try await group.next() == true, "D5 listener exited early")
                await transport.shutdown()
                try require(try await group.next() == false, "D5 listener not joined")
            }
            let activity = await transport.activity
            try require(activity.connections == 0 && activity.requests == 0 && activity.writeTimeouts == 0, "D5 HTTP not drained")
        }
        try await drained(server, effect, plan)
    }
}
