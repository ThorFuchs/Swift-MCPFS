// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

private actor Backend: FilesystemBackend {
    var data = Data("abc".utf8)
    var reads: [Data] = [], calls: [Data] = []
    var hold = false
    var waiter: CheckedContinuation<Void, Never>?
    func set(_ value: String) { data = Data(value.utf8) }
    func suspendRead() { hold = true }
    func waiting() -> Bool { waiter != nil }
    func resumeRead() { hold = false; waiter?.resume(); waiter = nil }
    func readResource(uri: String) async throws -> Data {
        reads.append(Data(uri.utf8))
        if hold && waiter == nil { await withCheckedContinuation { waiter = $0 } }
        return data
    }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput {
        calls.append(Data(name.utf8)); return .init(bytes: arguments, isError: true)
    }
    func counts() -> [Int] { [reads.count, calls.count] }
}
private func mount(_ backend: Backend, allow: Bool = false) -> Mount {
    Mount(name: "demo", backend: backend, items: [
        .init(kind: .resource, key: "resource://a/../b"),
        .init(kind: .tool, key: "run", metadata: Data("metadata".utf8))
    ], allowedTools: allow ? [Data("run".utf8)] : [])
}

@Test func catalogAndExactIdentity() async throws {
    let b = Backend()
    let composed = "\u{e9}", decomposed = "e\u{301}"
    let fs = try VirtualFilesystem(mounts: [.init(name: "demo", backend: b, items: [
        .init(kind: .resource, key: composed), .init(kind: .resource, key: decomposed),
        .init(kind: .resource, key: "../../escape")])])
    let entries = try await fs.list("/demo/resources")
    #expect(entries.count == 3)
    #expect(Set(entries.map(\.path)).count == 3)
    #expect(Set(entries.compactMap { $0.remoteKey.map { Data($0.utf8) } }) == [Data(composed.utf8), Data(decomposed.utf8), Data("../../escape".utf8)])
    #expect(await b.counts() == [0, 0])
    await #expect(throws: FilesystemError.notFound) { try await fs.lookup("/demo/resources/../tools") }
    await #expect(throws: FilesystemError.notFound) { try await fs.lookup("/DEMO") }
    #expect(throws: FilesystemError.duplicateIdentity) { try VirtualFilesystem(mounts: [mount(b), mount(b)]) }
    #expect(throws: FilesystemError.invalidCatalog) { try VirtualFilesystem(mounts: [.init(name: "..", backend: b, items: [])]) }
    #expect(throws: FilesystemError.duplicateIdentity) { try VirtualFilesystem(mounts: [.init(name: "demo", backend: b, items: [.init(kind: .tool, key: "x"), .init(kind: .tool, key: "x")])]) }
    #expect(throws: FilesystemError.limitExceeded) { try VirtualFilesystem(mounts: [mount(b)], limits: .init(catalogEntries: 2)) }
}

@Test func snapshotsAndHandles() async throws {
    let b = Backend(), fs = try VirtualFilesystem(mounts: [mount(b)])
    let path = try #require(try await fs.list("/demo/resources").first?.path)
    let h = try await fs.open(path)
    await b.set("xyz")
    let h2 = try await fs.open(path)
    #expect(try await fs.read(h, offset: 1, count: Int.max) == Data("bc".utf8))
    #expect(try await fs.read(h2, offset: 0, count: 10) == Data("xyz".utf8))
    #expect(try await fs.read(h, offset: Int.max, count: Int.max).isEmpty)
    await #expect(throws: FilesystemError.invalidRange) { try await fs.read(h, offset: -1, count: 1) }
    let other = try VirtualFilesystem(mounts: [mount(b)])
    await #expect(throws: FilesystemError.invalidHandle) { try await other.read(h, offset: 0, count: 1) }
    try await fs.release(h)
    await #expect(throws: FilesystemError.invalidHandle) { try await fs.release(h) }
    await fs.shutdown()
    await #expect(throws: FilesystemError.closed) { try await fs.read(h2, offset: 0, count: 1) }
}

@Test func toolsRequireExplicitPermissionAndInvocation() async throws {
    let b = Backend(), denied = try VirtualFilesystem(mounts: [mount(b)])
    let fs = try VirtualFilesystem(mounts: [mount(b, allow: true)])
    let path = try #require(try await fs.list("/demo/tools").first?.path)
    let h = try await fs.open(path)
    #expect(try await fs.read(h, offset: 0, count: 100) == Data("metadata".utf8))
    #expect(await b.counts() == [0, 0])
    await #expect(throws: FilesystemError.denied) { try await denied.invoke(path, arguments: Data()) }
    let result = try await fs.invoke(path, arguments: Data("{}".utf8))
    #expect(result == ToolOutput(bytes: Data("{}".utf8), isError: true))
    #expect(await b.counts() == [0, 1])
    await #expect(throws: FilesystemError.notTool) { try await fs.invoke("/demo/resources", arguments: Data()) }
}

@Test func limitsAndInflightShutdown() async throws {
    let b = Backend()
    let fs = try VirtualFilesystem(mounts: [mount(b)], limits: .init(openHandles: 1, fileBytes: 4, snapshotBytes: 4))
    let path = try #require(try await fs.list("/demo/resources").first?.path)
    await b.suspendRead()
    let task = Task { try await fs.open(path) }
    for _ in 0..<1000 {
        if await b.waiting() { break }
        try await Task.sleep(for: .milliseconds(1))
    }
    guard await b.waiting() else {
        task.cancel(); await b.resumeRead()
        Issue.record("backend read did not enter suspension"); return
    }
    await #expect(throws: FilesystemError.limitExceeded) { try await fs.open(path) }
    await fs.shutdown()
    await b.resumeRead()
    await #expect(throws: FilesystemError.closed) { try await task.value }
    let fs2 = try VirtualFilesystem(mounts: [mount(b)], limits: .init(openHandles: 1, fileBytes: 4, snapshotBytes: 4))
    await b.set("12345")
    await #expect(throws: FilesystemError.limitExceeded) { try await fs2.open(path) }
    await b.set("ok")
    let h = try await fs2.open(path)
    try await fs2.release(h)
    #expect(await b.counts() == [3, 0])
}

@Test func cancellationRetiresReservation() async throws {
    let b = Backend(), fs = try VirtualFilesystem(mounts: [mount(b)], limits: .init(openHandles: 1))
    let path = try #require(try await fs.list("/demo/resources").first?.path)
    await b.suspendRead()
    let task = Task { try await fs.open(path) }
    for _ in 0..<1000 {
        if await b.waiting() { break }
        try await Task.sleep(for: .milliseconds(1))
    }
    guard await b.waiting() else {
        task.cancel(); await b.resumeRead()
        Issue.record("backend read did not enter suspension"); return
    }
    task.cancel(); await b.resumeRead()
    await #expect(throws: CancellationError.self) { try await task.value }
    let h = try await fs.open(path)
    #expect(try await fs.read(h, offset: 0, count: 10) == Data("abc".utf8))
    try await fs.release(h)
}

@Test func exactToolAllowlistAndByteLimits() async throws {
    let b = Backend(), a = "\u{e9}", d = "e\u{301}"
    let fs = try VirtualFilesystem(mounts: [.init(name: "demo", backend: b, items: [
        .init(kind: .tool, key: a), .init(kind: .tool, key: d)
    ], allowedTools: [Data(a.utf8)])], limits: .init(toolBytes: 2))
    let items = try await fs.list("/demo/tools")
    let p = try #require(items.first { $0.remoteKey.map { Data($0.utf8) } == Data(a.utf8) }?.path)
    let q = try #require(items.first { $0.remoteKey.map { Data($0.utf8) } == Data(d.utf8) }?.path)
    await #expect(throws: FilesystemError.denied) { try await fs.invoke(q, arguments: Data()) }
    await #expect(throws: FilesystemError.limitExceeded) { try await fs.invoke(p, arguments: Data([1, 2, 3])) }
    #expect(await b.counts() == [0, 0])
    _ = try await fs.invoke(p, arguments: Data([1, 2]))
    #expect(await b.calls == [Data(a.utf8)])
}
