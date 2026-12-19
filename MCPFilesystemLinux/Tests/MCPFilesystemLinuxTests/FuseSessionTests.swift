// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Synchronization
import Testing
import MCPFilesystem
@testable import MCPFilesystemLinux

private actor SessionBackend: FilesystemBackend {
    var calls = 0, reads = 0
    var held = false
    var waiter: CheckedContinuation<Void, Never>?
    func hold() { held = true }
    func entered() -> Bool { waiter != nil }
    func resume() { held = false; waiter?.resume(); waiter = nil }
    func readResource(uri: String) async throws -> Data {
        reads += 1
        if held { await withCheckedContinuation { waiter = $0 } }
        return Data("hello".utf8)
    }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput {
        calls += 1
        return .init(bytes: arguments, isError: false, projection: .init(bytes: arguments, status: .json))
    }
}
private final class ReplyLog: Sendable {
    struct State: Sendable { var packets: [Data] = []; var fail: Int32?; var attempts = 0 }
    let state = Mutex(State())
    func send(_ packet: Data) throws {
        try state.withLock { s in
            s.attempts += 1
            if let error = s.fail { s.fail = nil; throw LinuxFailure(error) }
            s.packets.append(packet)
        }
    }
    func failNext(_ error: Int32) { state.withLock { $0.fail = error } }
    var packets: [Data] { state.withLock { $0.packets } }
    var attempts: Int { state.withLock { $0.attempts } }
}
private func word<T: FixedWidthInteger>(_ x: T) -> Data { var v = x; return withUnsafeBytes(of: &v) { Data($0) } }
private func request(_ op: UInt32, _ id: UInt64, _ ino: UInt64 = 1, _ body: Data = Data(), uid: UInt32 = 1001) -> Data {
    word(UInt32(40 + body.count)) + word(op) + word(id) + word(ino) + word(uid) + word(UInt32(1002)) + word(UInt32(42)) + word(UInt32(0)) + body
}
private func initBody(_ minor: UInt32 = 41) -> Data { word(UInt32(7)) + word(minor) + word(UInt32(0)) + word(UInt32(0)) }
private func openBody(_ flags: Int32 = O_RDONLY) -> Data { word(flags) + word(UInt32(0)) }
private func releaseBody(_ fh: UInt64) -> Data { word(fh) + Data(repeating: 0, count: 16) }
private func readBody(_ fh: UInt64, _ offset: UInt64, _ size: UInt32) -> Data { word(fh) + word(offset) + word(size) + Data(repeating: 0, count: 20) }
private func ioctlBody(_ fh: UInt64, _ cmd: UInt32, _ input: Data = Data(), output: UInt32 = 0) -> Data {
    word(fh) + word(UInt32(0)) + word(cmd) + word(UInt64(0)) + word(UInt32(input.count)) + word(output) + input
}
private func field<T: FixedWidthInteger>(_ type: T.Type, _ data: Data, _ i: Int) -> T {
    data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: T.self) }
}
private func waitUntil(_ predicate: () async -> Bool) async throws {
    for _ in 0..<1000 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(2)) }
    throw LinuxFailure(ETIMEDOUT)
}
private func packet(_ log: ReplyLog, _ id: UInt64) async throws -> Data {
    try await waitUntil { log.packets.contains { field(UInt64.self, $0, 8) == id } }
    let p = try #require(log.packets.first { field(UInt64.self, $0, 8) == id })
    #expect(field(UInt32.self, p, 0) == p.count)
    return p
}
private func setup(_ backend: SessionBackend, max: Int = 16, handles: Int = 64) async throws -> (LinuxFilesystemView, FuseSession, ReplyLog) {
    let mount = Mount(name: "a", backend: backend, items: [.init(kind: .resource, key: "foo://a/b"), .init(kind: .tool, key: "run", metadata: Data("metadata".utf8))], allowedTools: [Data("run".utf8)])
    let view = try await LinuxFilesystemView.create(vfs: VirtualFilesystem(mounts: [mount], layout: .merged), uid: 1001, gid: 1002, maximumHandles: handles)
    let log = ReplyLog()
    return (view, try FuseSession(view: view, owner: 1001, maximumRequests: max, sink: log.send), log)
}
private func find(_ view: LinuxFilesystemView, _ path: String) async throws -> UInt64 {
    var ino: UInt64 = 1
    for part in path.split(separator: "/") { ino = try await view.lookup(parent: ino, name: String(part)) }
    return ino
}

@Test func fuseInitAndReadLifecycle() async throws {
    let backend = SessionBackend(), (view, session, log) = try await setup(backend)
    try await session.accept(request(26, 1, 0, initBody()))
    let initReply = try await packet(log, 1)
    #expect(initReply.count == 80 && field(UInt32.self, initReply, 16) == 7 && field(UInt32.self, initReply, 20) == 31)
    #expect(field(UInt32.self, initReply, 28) == 0)
    try await session.accept(request(1, 2, 1, Data("resources\0".utf8)))
    let lookup = try await packet(log, 2)
    #expect(field(Int32.self, lookup, 4) == 0 && lookup.count == 144)
    let ino = try await find(view, "/resources/foo/a/b")
    try await session.accept(request(14, 3, ino, openBody()))
    let open = try await packet(log, 3), fh = field(UInt64.self, open, 16)
    try await session.accept(request(15, 4, ino, readBody(fh, 1, 4)))
    #expect(try await packet(log, 4).dropFirst(16) == Data("ello".utf8))
    try await session.accept(request(18, 5, ino, releaseBody(fh)))
    #expect(try await packet(log, 5).count == 16)
    try await session.accept(request(2, 6, ino, word(UInt64(1))))
    try await session.accept(request(42, 7, 0, word(UInt32(1)) + word(UInt32(0)) + word(ino) + word(UInt64(1))))
    try await session.accept(request(38, 8, 0))
    try await session.shutdown()
    #expect(log.packets.map { field(UInt64.self, $0, 8) } == [1, 2, 3, 4, 5, 8])
    #expect(await backend.reads == 1)
    #expect(await session.outstanding == 0)
    await #expect(throws: LinuxFailure(ENODEV)) { try await view.attributes(1) }
}

@Test func fuseDirectoryAndRestrictedInvocation() async throws {
    let backend = SessionBackend(), (view, session, log) = try await setup(backend)
    try await session.accept(request(26, 1, 0, initBody() + Data(repeating: 0, count: 48)))
    try await session.accept(request(27, 2, 1, openBody()))
    let dir = field(UInt64.self, try await packet(log, 2), 16)
    try await session.accept(request(28, 3, 1, readBody(dir, 0, 4096)))
    #expect(try await packet(log, 3).count > 16)
    try await session.accept(request(29, 4, 1, releaseBody(dir)))
    _ = try await packet(log, 4)
    let ino = try await find(view, "/tools/run")
    try await session.accept(request(14, 5, ino, openBody()))
    let fh = field(UInt64.self, try await packet(log, 5), 16)
    try await session.accept(request(39, 6, ino, ioctlBody(fh, LinuxIOCTL.append, try InvocationFrame.encode(Data("{}".utf8)))))
    _ = try await packet(log, 6)
    try await session.accept(request(39, 7, ino, ioctlBody(fh, LinuxIOCTL.run)))
    #expect(field(Int32.self, try await packet(log, 7), 16) == 1)
    try await session.accept(request(39, 8, ino, ioctlBody(fh, LinuxIOCTL.next, output: 4096)))
    #expect(try InvocationFrame.decode(Data(await packet(log, 8).dropFirst(32))) == Data("{}".utf8))
    try await session.accept(request(39, 9, ino, ioctlBody(fh, LinuxIOCTL.run)))
    #expect(field(Int32.self, try await packet(log, 9), 4) == -EALREADY)
    #expect(await backend.calls == 1)
    try await session.shutdown()
}

@Test func fuseInterruptSaturationAndReleaseMargin() async throws {
    let backend = SessionBackend(), (view, session, log) = try await setup(backend, max: 1, handles: 2)
    try await session.accept(request(26, 1, 0, initBody()))
    let ino = try await find(view, "/resources/foo/a/b")
    try await session.accept(request(27, 2, 1, openBody()))
    let dir = field(UInt64.self, try await packet(log, 2), 16)
    try await waitUntil { await session.outstanding == 0 }
    await backend.hold()
    try await session.accept(request(14, 3, ino, openBody()))
    try await waitUntil { await backend.entered() }
    try await session.accept(request(3, 4, 1, Data(repeating: 0, count: 16)))
    #expect(field(Int32.self, try await packet(log, 4), 4) == -EAGAIN)
    try await session.accept(request(29, 5, 1, releaseBody(dir)))
    #expect(field(Int32.self, try await packet(log, 5), 4) == 0)
    try await session.accept(request(36, 6, 0, word(UInt64(3))))
    await backend.resume()
    #expect(field(Int32.self, try await packet(log, 3), 4) == -EINTR)
    try await waitUntil { await session.outstanding == 0 }
    try await session.accept(request(36, 7, 0, word(UInt64(999))))
    #expect(field(Int32.self, try await packet(log, 7), 4) == -EAGAIN)
    #expect(!log.packets.contains { field(UInt64.self, $0, 8) == 6 })
    try await session.accept(request(14, 8, ino, openBody()))
    #expect(field(Int32.self, try await packet(log, 8), 4) == 0)
    try await session.shutdown()
}

@Test func fuseOwnerMalformedAndNegotiationRejection() async throws {
    let (_, session, log) = try await setup(SessionBackend())
    try await session.accept(request(26, 1, 0, initBody()))
    try await session.accept(request(1, 2, 1, Data("resources\0".utf8), uid: 2000))
    #expect(field(Int32.self, try await packet(log, 2), 4) == -EACCES)
    try await session.accept(request(16, 3))
    #expect(field(Int32.self, try await packet(log, 3), 4) == -EROFS)
    try await session.accept(request(1, 4, 1, Data("a/b\0".utf8)))
    #expect(field(Int32.self, try await packet(log, 4), 4) == -EINVAL)
    try await session.accept(request(99, 5))
    #expect(field(Int32.self, try await packet(log, 5), 4) == -ENOSYS)
    await #expect(throws: LinuxFailure(EPROTO)) { try await session.accept(Data(repeating: 0, count: 40)) }
    await #expect(throws: LinuxFailure(EPROTO)) { try await session.shutdown() }
    let (_, old, oldLog) = try await setup(SessionBackend())
    await #expect(throws: LinuxFailure(EPROTO)) { try await old.accept(request(26, 1, 0, initBody(30))) }
    await #expect(throws: LinuxFailure(EPROTO)) { try await old.shutdown() }
    #expect(oldLog.packets.isEmpty)
}

@Test func fuseAbandonedOpenRetiresHandleAndFatalSinkStopsSession() async throws {
    let backend = SessionBackend(), (view, session, log) = try await setup(backend, handles: 1)
    try await session.accept(request(26, 1, 0, initBody()))
    let ino = try await find(view, "/resources/foo/a/b")
    log.failNext(ENOENT)
    try await session.accept(request(14, 2, ino, openBody()))
    try await waitUntil { await session.outstanding == 0 }
    try await session.accept(request(14, 3, ino, openBody()))
    #expect(field(Int32.self, try await packet(log, 3), 4) == 0)
    #expect(log.attempts == 3 && log.packets.count == 2)
    log.failNext(EIO)
    try await session.accept(request(3, 4, 1, Data(repeating: 0, count: 16)))
    try await waitUntil { !(await session.accepting) }
    await #expect(throws: LinuxFailure(EIO)) { try await session.shutdown() }
    #expect(log.attempts == 4 && log.packets.count == 2)
    #expect(await session.outstanding == 0)
}

@Test func fuseDestroyJoinsSuspendedRequestWithoutLateReply() async throws {
    let backend = SessionBackend(), (view, session, log) = try await setup(backend)
    try await session.accept(request(26, 1, 0, initBody()))
    let ino = try await find(view, "/resources/foo/a/b")
    await backend.hold()
    try await session.accept(request(14, 2, ino, openBody()))
    try await waitUntil { await backend.entered() }
    try await session.accept(request(38, 3, 0))
    let join = Task { try await session.shutdown() }
    #expect(await session.outstanding == 1)
    await backend.resume()
    try await join.value
    #expect(log.packets.map { field(UInt64.self, $0, 8) } == [1, 3])
    #expect(await session.outstanding == 0)
    await #expect(throws: LinuxFailure(ENODEV)) { try await view.attributes(1) }
}

@Test func fuseDescriptorSocketTransportJoinsAndCloses() async throws {
    let (view, unused, _) = try await setup(SessionBackend())
    // The setup helper constructed an unused session but did not admit any work;
    // the descriptor driver is the only session serving this fresh view.
    _ = unused
    var pair = [Int32](repeating: -1, count: 2)
    try #require(socketpair(AF_UNIX, Int32(SOCK_SEQPACKET.rawValue), 0, &pair) == 0)
    let server = pair[0], client = pair[1]
    defer { _ = Glibc.close(client) }
    let serve = Task { try await FuseDescriptorDriver.serveOwned(server, view: view, owner: 1001, channel: .testSocket) }
    func exchange(_ message: Data) async throws -> Data {
        let n = message.withUnsafeBytes { Glibc.send(client, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
        guard n == message.count else { throw LinuxFailure(EIO) }
        var p = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
        // Bounded wait on the peer; the server runs independently.
        guard poll(&p, 1, 2000) > 0 else { throw LinuxFailure(ETIMEDOUT) }
        var bytes = Data(count: 8192)
        let count = bytes.withUnsafeMutableBytes { Glibc.recv(client, $0.baseAddress, $0.count, Int32(MSG_TRUNC)) }
        guard (16...8192).contains(count) else { throw LinuxFailure(EIO) }
        return Data(bytes.prefix(count))
    }
    do {
        let hello = try await exchange(request(26, 1, 0, initBody()))
        #expect(field(UInt32.self, hello, 20) == 31)
        let attr = try await exchange(request(3, 2, 1, Data(repeating: 0, count: 16)))
        #expect(field(Int32.self, attr, 4) == 0 && field(UInt64.self, attr, 8) == 2)
        let end = try await exchange(request(38, 3, 0))
        #expect(end.count == 16 && field(UInt64.self, end, 8) == 3)
        let receipt = try await serve.value
        #expect(receipt.negotiated && receipt.destroyed)
        var byte: UInt8 = 0
        #expect(Glibc.recv(client, &byte, 1, Int32(MSG_DONTWAIT)) == 0)
    } catch { serve.cancel(); _ = await serve.result; throw error }
}

@Test func fuseXattrsAndStatfsWireContract() async throws {
    let backend = SessionBackend(), (view, session, log) = try await setup(backend)
    try await session.accept(request(26, 1, 0, initBody()))
    let ino = try await find(view, "/tools/run")
    func attr(_ size: UInt32, _ name: String) -> Data { word(size) + word(UInt32(0)) + Data((name + "\0").utf8) }
    try await session.accept(request(17, 2, ino))
    let fs = try await packet(log, 2)
    #expect(fs.count == 96 && field(UInt32.self, fs, 56) == 4096 && field(UInt32.self, fs, 60) == 255)
    try await session.accept(request(22, 3, ino, attr(0, "user.mcp.name")))
    let length = try await packet(log, 3)
    #expect(length.count == 24 && field(UInt32.self, length, 16) == 3)
    try await session.accept(request(22, 4, ino, attr(3, "user.mcp.name")))
    #expect(try await packet(log, 4).dropFirst(16) == Data("run".utf8))
    try await session.accept(request(22, 5, ino, attr(2, "user.mcp.name")))
    #expect(field(Int32.self, try await packet(log, 5), 4) == -ERANGE)
    try await session.accept(request(22, 6, ino, attr(0, "user.mcp.mime_type")))
    #expect(field(Int32.self, try await packet(log, 6), 4) == -ENODATA)
    try await session.accept(request(23, 7, ino, word(UInt32(64)) + word(UInt32(0))))
    #expect(field(Int32.self, try await packet(log, 7), 4) == -ERANGE)
    try await session.accept(request(23, 9, ino, word(UInt32(128)) + word(UInt32(0))))
    #expect(try await packet(log, 9).dropFirst(16) == Data("user.mcp.kind\0user.mcp.name\0user.mcp.origin\0user.mcp.tool_metadata\0user.mcp.tool_metadata_size\0".utf8))
    try await session.accept(request(21, 8, ino))
    #expect(field(Int32.self, try await packet(log, 8), 4) == -EROFS)
    #expect(await backend.calls == 0)
    #expect(await backend.reads == 0)
    try await session.shutdown()
}
