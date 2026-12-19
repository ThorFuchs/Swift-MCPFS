// SPDX-License-Identifier: Apache-2.0
// Wave 1 R2 qualification provider only; not a replacement product fixture or SDK.
import Foundation
import Glibc
import JSON
import MCPProtocol
import MCPServer
import MCPHTTP

private let uri = "resource://demo/text"
private enum Failure: Error { case input, control, listener, cleanup }
private func emit(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}
private func json(_ text: String) throws -> JSON {
    try WireCodec.parse(Array(text.utf8), limits: .balanced).result
}
private actor Reads {
    private var count = 0
    private var held = false
    private var armed = false
    func arm() throws {
        guard count == 0, !armed else { throw Failure.control }
        armed = true
        held = true
    }
    func release() throws {
        guard held, count == 1 else { throw Failure.control }
        held = false
    }
    func next() async throws -> JSON {
        guard count < 128 else { throw Failure.control }
        count += 1
        emit("CACHE_READ sequence=\(count)")
        let version = count
        if held {
            guard version == 1 else { throw Failure.control }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while held {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Failure.control }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let content = JSON.object(try JSONObject(members: [
            .init("uri", value: .string(uri)), .init("mimeType", value: .string("text/plain")),
            .init("text", value: .string("version-\(version)"))]))
        return .object(try JSONObject(members: [.init("resultType", value: .string("complete")),
                                               .init("contents", value: .array([content]))]))
    }
    func total() -> Int { count }
}
// One finite line, no blocking read on the cooperative executor. No shell, path,
// arbitrary request or external endpoint is accepted on this control channel.
private func line() async throws -> String? {
    var bytes: [UInt8] = []
    while true {
        try Task.checkCancellation()
        var event = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let n = poll(&event, 1, 0)
        if n < 0 && errno == EINTR { continue }
        guard n >= 0 else { throw Failure.control }
        if n == 0 { try await Task.sleep(for: .milliseconds(5)); continue }
        guard event.revents & Int16(POLLIN | POLLHUP) != 0 else { throw Failure.control }
        var byte: UInt8 = 0
        let got = Glibc.read(STDIN_FILENO, &byte, 1)
        if got == 0 { guard bytes.isEmpty else { throw Failure.control }; return nil }
        if got < 0 && errno == EINTR { continue }
        guard got == 1 else { throw Failure.control }
        if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
        guard bytes.count < 64, (32...126).contains(byte) else { throw Failure.control }
        bytes.append(byte)
    }
}
private func controls(server: Server, principal: VerifiedPrincipal, reads: Reads) async throws {
    var sequence = 0
    while let command = try await line() {
        let fields = command.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 2, let id = Int(fields[1]), id == sequence + 1, id <= 256 else { throw Failure.control }
        sequence = id
        switch fields[0] {
        case "status": break
        case "arm": try await reads.arm()
        case "release": try await reads.release()
        case "update":
            guard await server.activity.subscriptions == 1 else { throw Failure.control }
            try await server.publish(.resourceUpdated(ScalarText(uri)), audience: .principal(principal))
        case "catalog":
            guard await server.activity.subscriptions == 1 else { throw Failure.control }
            try await server.publish(.resourcesChanged, audience: .principal(principal))
        case "close":
            guard await server.activity.subscriptions == 1 else { throw Failure.control }
            await server.closeSubscriptions()
        case "stop": emit("CACHE_CONTROL id=\(id) stop"); return
        default: throw Failure.control
        }
        let activity = await server.activity
        emit("CACHE_CONTROL id=\(id) \(fields[0]) reads=\(await reads.total()) subscriptions=\(activity.subscriptions)")
    }
}
private func run() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count == 1, let ttl = Int64(args[0]), [0, 2500, 30000].contains(ttl) else { throw Failure.input }
    let reads = Reads()
    let provider = ResourceProvider(definition: try json(#"{"uri":"resource://demo/text","name":"text","mimeType":"text/plain"}"#)) { _, context in
        try context.checkCancellation()
        return try await reads.next()
    }
    let server = try await Server.make(info: json(#"{"name":"w1-cache-qualification","version":"2"}"#),
        catalog: ServerCatalog(resources: [provider], cache: CacheHints(ttlMilliseconds: ttl, scope: .private), listChanged: [.listResources], resourceSubscriptions: true),
        cursors: CursorProtector(keys: [.init(identifier: ScalarText("p03e"), material: Data(repeating: 7, count: 32))],
                                 active: ScalarText("p03e"), clock: { 1000 }))
    let principal = VerifiedPrincipal(subject: ScalarText("cache-fixture"), issuer: ScalarText("development"),
                                      resource: ScalarText("loopback"), scopes: [])
    // SSE is required for the streaming subscription witness. JSON is not
    // mislabeled as a subscription transport.
    let transport = try HTTPTransport(server: server, configuration: .init(
        host: "127.0.0.1", port: 0,
        authority: AuthorityPolicy(authorities: ["127.0.0.1"], origins: [], portPolicy: .boundListener),
        security: .loopbackDevelopment(principal), responseMode: .sse,
        connections: 8, ioMilliseconds: 10000, drainMilliseconds: 1000))
    try await withThrowingTaskGroup(of: Bool.self) { group in
        group.addTask {
            try await transport.run { address in
                guard address.host == "127.0.0.1", !address.tls, (1...65535).contains(address.port) else { throw Failure.listener }
                emit("FIXTURE_READY port=\(address.port)")
            }
            return false
        }
        group.addTask { try await controls(server: server, principal: principal, reads: reads); return true }
        do {
            guard try await group.next() == true else { throw Failure.listener }
            await transport.shutdown()
            guard try await group.next() == false else { throw Failure.listener }
        } catch { await transport.shutdown(); group.cancelAll(); throw error }
    }
    let http = await transport.activity, core = await server.activity
    emit("CACHE_FIXTURE_JOIN reads=\(await reads.total()) connections=\(http.connections) requests=\(http.requests) subscriptions=\(core.subscriptions) active=\(core.active) leases=\(core.leases)")
    guard http.connections == 0, http.requests == 0, http.writeTimeouts == 0,
          core.subscriptions == 0, core.active == 0, core.queued == 0, core.requests == 0,
          core.leases == 0, core.eventBytes == 0 else { throw Failure.cleanup }
}
do { try await run() }
catch { FileHandle.standardError.write(Data("CACHE_FIXTURE_HOLD\n".utf8)); exit(1) }
