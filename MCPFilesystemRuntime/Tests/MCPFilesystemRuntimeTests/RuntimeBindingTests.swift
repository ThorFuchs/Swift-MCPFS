// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Testing
import JSON
import MCPProtocol
import MCPClient
import MCPServer
import MCPHTTP
import MCPFilesystem
import MCPFilesystemHost
import MCPFilesystemLinux
@testable import MCPFilesystemRuntime

private func json(_ text: String) throws -> JSON {
    try WireCodec.parse(Array(text.utf8), limits: .balanced).result
}
private enum WitnessFailure: Error { case socket, reply, deadline, missingReceipt }
private actor Witness {
    var reads = 0, calls = 0, handoffs = 0, finalizes = 0
    func read() { reads += 1 }
    func call() { calls += 1 }
    func handoff() { handoffs += 1 }
    func finalize() { finalizes += 1 }
    func counts() -> [Int] { [reads, calls, handoffs, finalizes] }
}
private func makeServer(_ witness: Witness) async throws -> Server {
    let resource = ResourceProvider(definition: try json(#"{"uri":"resource://demo/text","name":"text","mimeType":"text/plain"}"#)) { _, _ in
        await witness.read()
        return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/text","text":"Hello MCPFS"}]}"#)
    }
    let tool = ToolRegistration(definition: try json(#"{"name":"run","inputSchema":{"type":"object"}}"#)) { _, _ in
        await witness.call()
        return try json(#"{"resultType":"complete","content":[{"type":"text","text":"ran"}]}"#)
    }
    return try await Server.make(info: json(#"{"name":"runtime-binding","version":"1"}"#),
        catalog: ServerCatalog(tools: [tool], resources: [resource]),
        cursors: CursorProtector(keys: [.init(identifier: ScalarText("runtime"), material: Data(repeating: 7, count: 32))],
                                 active: ScalarText("runtime"), clock: { 1000 }))
}
private func withHTTP(_ witness: Witness, mode: HTTPTransport.ResponseMode,
                      _ body: @escaping @Sendable (String) async throws -> Void) async throws {
    let server = try await makeServer(witness)
    let principal = VerifiedPrincipal(subject: ScalarText("runtime"), issuer: ScalarText("development"),
                                      resource: ScalarText("loopback"), scopes: [])
    let transport = try HTTPTransport(server: server, configuration: .init(
        host: "127.0.0.1", port: 0,
        authority: AuthorityPolicy(authorities: ["127.0.0.1"], origins: [], portPolicy: .boundListener),
        security: .loopbackDevelopment(principal), responseMode: mode,
        connections: 8, ioMilliseconds: 10000, drainMilliseconds: 1000))
    let ready = AsyncStream<HTTPTransport.Address>.makeStream(bufferingPolicy: .bufferingNewest(1))
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            defer { ready.continuation.finish() }
            try await transport.run { address in ready.continuation.yield(address) }
        }
        do {
            var iterator = ready.stream.makeAsyncIterator()
            let address = try #require(await iterator.next())
            #expect(address.host == "127.0.0.1" && !address.tls && (1...65535).contains(address.port))
            try await body("http://127.0.0.1:\(address.port)/mcp")
        } catch {
            await transport.shutdown(); group.cancelAll(); throw error
        }
        await transport.shutdown()
        try await group.waitForAll()
    }
    let activity = await transport.activity
    #expect(activity.connections == 0 && activity.requests == 0 && activity.writeTimeouts == 0)
}

/// The kernel transport is deliberately replaced only by a real Linux
/// SOCK_SEQPACKET peer, not the SDK Client/Server or production driver.
private func word<T: FixedWidthInteger>(_ x: T) -> Data {
    var value = x
    return withUnsafeBytes(of: &value) { Data($0) }
}
private func field<T: FixedWidthInteger>(_ type: T.Type, _ data: Data, _ offset: Int) throws -> T {
    guard offset >= 0, offset <= data.count, MemoryLayout<T>.size <= data.count - offset else { throw WitnessFailure.reply }
    return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
}
private func exchange(_ fd: Int32, opcode: UInt32, id: UInt64, inode: UInt64 = 1,
                      body: Data = Data(), expectedError: Int32 = 0) async throws -> Data {
    let packet = word(UInt32(40 + body.count)) + word(opcode) + word(id) + word(inode)
        + word(geteuid()) + word(getegid()) + word(UInt32(getpid())) + word(UInt32(0)) + body
    let sent = packet.withUnsafeBytes { Glibc.send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
    guard sent == packet.count else { throw WitnessFailure.socket }
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while ContinuousClock.now < deadline {
        try Task.checkCancellation()
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let count = poll(&event, 1, 0)
        if count < 0 && errno == EINTR { continue }
        guard count >= 0 else { throw WitnessFailure.socket }
        if count == 0 { try await Task.sleep(for: .milliseconds(5)); continue }
        guard event.revents & Int16(POLLIN) != 0 else { throw WitnessFailure.socket }
        var bytes = Data(count: 8192)
        let n = bytes.withUnsafeMutableBytes { Glibc.recv(fd, $0.baseAddress, $0.count, Int32(MSG_TRUNC)) }
        guard (16...bytes.count).contains(n) else { throw WitnessFailure.reply }
        let reply = Data(bytes.prefix(n))
        guard try field(UInt32.self, reply, 0) == n,
              try field(UInt64.self, reply, 8) == id,
              try field(Int32.self, reply, 4) == -expectedError else { throw WitnessFailure.reply }
        return reply
    }
    throw WitnessFailure.deadline
}
private func exercise(_ fd: Int32, witness: Witness) async throws {
    let initReply = try await exchange(fd, opcode: 26, id: 1, inode: 0,
        body: word(UInt32(7)) + word(UInt32(31)) + word(UInt32(0)) + word(UInt32(0)))
    #expect(try field(UInt32.self, initReply, 16) == 7)
    #expect(try field(UInt32.self, initReply, 20) == 31)
    var inode: UInt64 = 1, id: UInt64 = 2
    for part in ["resources", "resource", "demo", "text"] {
        let reply = try await exchange(fd, opcode: 1, id: id, inode: inode, body: Data((part + "\0").utf8))
        inode = try field(UInt64.self, reply, 16); id += 1
    }
    #expect(await witness.counts() == [0, 0, 1, 0])
    let opened = try await exchange(fd, opcode: 14, id: id, inode: inode, body: word(Int32(O_RDONLY)) + word(UInt32(0)))
    let handle = try field(UInt64.self, opened, 16); id += 1
    let read = try await exchange(fd, opcode: 15, id: id, inode: inode,
        body: word(handle) + word(UInt64(0)) + word(UInt32(4096)) + Data(repeating: 0, count: 20))
    #expect(Data(read.dropFirst(16)) == Data("Hello MCPFS".utf8)); id += 1
    _ = try await exchange(fd, opcode: 18, id: id, inode: inode, body: word(handle) + Data(repeating: 0, count: 16)); id += 1
    let tools = try await exchange(fd, opcode: 1, id: id, body: Data("tools\0".utf8)); id += 1
    let toolsInode = try field(UInt64.self, tools, 16)
    let tool = try await exchange(fd, opcode: 1, id: id, inode: toolsInode, body: Data("run\0".utf8)); id += 1
    let toolInode = try field(UInt64.self, tool, 16)
    let toolOpen = try await exchange(fd, opcode: 14, id: id, inode: toolInode, body: word(Int32(O_RDONLY)) + word(UInt32(0))); id += 1
    let toolHandle = try field(UInt64.self, toolOpen, 16)
    // Metadata visibility must not authorize dispatch. RUN fails before provider.
    let ioctl = word(toolHandle) + word(UInt32(0)) + word(LinuxIOCTL.run) + word(UInt64(0)) + word(UInt32(0)) + word(UInt32(0))
    _ = try await exchange(fd, opcode: 39, id: id, inode: toolInode, body: ioctl, expectedError: EACCES); id += 1
    _ = try await exchange(fd, opcode: 18, id: id, inode: toolInode, body: word(toolHandle) + Data(repeating: 0, count: 16)); id += 1
    #expect(await witness.counts() == [1, 0, 1, 0])
    _ = try await exchange(fd, opcode: 38, id: id, inode: 0)
}

@Suite(.serialized) struct RuntimeBindingTests {
    @Test(arguments: [HTTPTransport.ResponseMode.json, .sse])
    func actualSDKHTTPAndDescriptorPath(mode: HTTPTransport.ResponseMode) async throws {
        let witness = Witness()
        try await withHTTP(witness, mode: mode) { endpoint in
            let plan = try MountPlan.parse([endpoint, "/tmp/runtime-qualification-only", "--resources", "--tools"])
            var pair: [Int32] = [-1, -1]
            try #require(socketpair(AF_UNIX, Int32(SOCK_SEQPACKET.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0, &pair) == 0)
            let peer = pair[0]
            defer { _ = Glibc.close(peer) }
            let lease = try LinuxOwnedDescriptor(adopting: pair[1])
            defer {
                do { try lease.closeIfUnconsumed() }
                catch { Issue.record("unconsumed descriptor cleanup failed") }
            }
            let receipt = try await withThrowingTaskGroup(of: MountRunReceipt?.self) { group in
                group.addTask {
                    try await LinuxHTTPMountRuntime.runBound(plan: plan,
                        credential: { _ in Issue.record("unexpected credential lookup"); return nil }, channel: .testSocket,
                        mountOwner: { admitted in
                            #expect(admitted.servers.count == 1)
                            #expect(await witness.counts() == [0, 0, 0, 0])
                            await witness.handoff()
                            return LinuxMountHandoff(descriptor: lease, finalize: { await witness.finalize() })
                        })
                }
                group.addTask { try await exercise(peer, witness: witness); return nil }
                var result: MountRunReceipt?
                while let next = try await group.next() { if let next { result = next } }
                guard let result else { throw WitnessFailure.missingReceipt }
                return result
            }
            #expect(receipt.cleanCompletion && receipt.discovered == 1 && receipt.closed == 1)
            #expect(await witness.counts() == [1, 0, 1, 1])
            #expect(throws: OwnedDescriptorError.alreadyConsumed) { try lease.take() }
        }
    }

    @Test func helperRequiredBeforeCredentialOrHandoff() async throws {
        let plan = try MountPlan.parse(["https://example.test", "/tmp/mcp", "--tools", "--execute-tools", "--allow-tool", "run", "--bearer-token-env", "TOKEN"])
        await #expect(throws: RuntimeBindingError.toolHelperNotAdmitted) {
            try await LinuxHTTPMountRuntime.runBound(plan: plan,
                credential: { _ in Issue.record("unexpected credential lookup"); return nil }, channel: .testSocket,
                mountOwner: { _ in Issue.record("unexpected handoff"); throw WitnessFailure.socket })
        }
    }
}
