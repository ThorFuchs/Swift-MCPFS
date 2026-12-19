// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

private actor MergeBackend: FilesystemBackend {
    let value: UInt8
    var calls = 0, reads = 0
    var held = false
    var waiter: CheckedContinuation<Void, Never>?
    init(_ value: UInt8) { self.value = value }
    func readResource(uri: String) async throws -> Data { reads += 1; return Data([value]) }
    func readSkill(uri: String) async throws -> Data { Data([value]) }
    func readSnapshot(uri: String, kind: CatalogItem.Kind) async throws -> ResourceSnapshot {
        reads += 1; return .init(bytes: Data([value]), cacheLifetime: .seconds(30))
    }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput {
        calls += 1
        if held { await withCheckedContinuation { waiter = $0 } }
        let bytes = arguments.isEmpty ? Data([value]) : arguments
        return .init(bytes: bytes, isError: false, projection: .init(bytes: bytes, status: .json))
    }
    func hold() { held = true }
    func entered() -> Bool { waiter != nil }
    func resume() { held = false; waiter?.resume(); waiter = nil }
}
private func mount(_ name: String, _ backend: MergeBackend, allow: Bool = true) -> Mount {
    Mount(name: name, backend: backend, items: [
        .init(kind: .resource, key: "foo://a/b", displayName: "Resource"),
        .init(kind: .skill, key: "skill://demo/SKILL.md", displayName: "Skill"),
        .init(kind: .skill, key: "skill://demo/support.txt"),
        .init(kind: .tool, key: "run", displayName: "Run")
    ], allowedTools: allow ? [Data("run".utf8)] : [])
}
private func read(_ fs: VirtualFilesystem, _ path: String) async throws -> Data {
    let h = try await fs.open(path); let b = try await fs.read(h, offset: 0, count: Int.max)
    try await fs.release(h); return b
}

@Test func mergedOriginsAreIndependentAndSearchIsCanonical() async throws {
    let a = MergeBackend(1), b = MergeBackend(2)
    let mounts = [mount("tools", a), mount("beta", b, allow: false)]
    let fs = try VirtualFilesystem(mounts: mounts, layout: .merged, cache: .init())
    #expect(try await fs.list("/").map(\.path) == ["/beta", "/resources", "/skills", "/tools", "/~server-tools"])
    #expect(try await fs.list("/tools").map(\.path) == ["/tools/beta:run", "/tools/tools:run"])
    #expect(try await read(fs, "/resources/foo/a/tools:b") == Data([1]))
    #expect(try await read(fs, "/~server-tools/resources/foo/a/b") == Data([1]))
    #expect(try await read(fs, "/resources/foo/a/beta:b") == Data([2]))
    #expect(await a.reads == 1)
    #expect(await b.reads == 1)
    #expect(try await read(fs, "/skills/tools:demo/support.txt") == Data([1]))
    #expect(try await read(fs, "/skills/beta:demo/SKILL.md") == Data([2]))
    #expect(try await fs.search("Run").map(\.path) == ["/tools/beta:run", "/tools/tools:run"])
    #expect(try await fs.search("Skill", kinds: [.skill]).map(\.path) == ["/skills/beta:demo/SKILL.md", "/skills/tools:demo/SKILL.md"])
    await #expect(throws: FilesystemError.denied) { try await fs.invoke("/tools/beta:run", arguments: Data()) }
    _ = try await fs.invoke("/tools/tools:run", arguments: Data())
    #expect(await a.calls == 1)
    #expect(await b.calls == 0)
    _ = try await read(fs, "/resources/foo/a/beta:b")
    _ = try await read(fs, "/resources/foo/a/tools:b")
    #expect(await a.reads == 3)
    #expect(await b.reads == 2)
    let reversed = try VirtualFilesystem(mounts: Array(mounts.reversed()), layout: .merged)
    let firstSkills = try await fs.list("/skills"), secondSkills = try await reversed.list("/skills")
    #expect(firstSkills == secondSkills)
    #expect(throws: FilesystemError.limitExceeded) {
        try VirtualFilesystem(mounts: mounts, limits: .init(catalogEntries: 30), layout: .merged)
    }
}

@Test func mergedFileDirectoryCollision() async throws {
    let a = MergeBackend(1), b = MergeBackend(2)
    let fs = try VirtualFilesystem(mounts: [
        .init(name: "a", backend: a, items: [.init(kind: .resource, key: "foo://root/x")]),
        .init(name: "b", backend: b, items: [.init(kind: .resource, key: "foo://root/x/y")])
    ], layout: .merged)
    #expect(try await read(fs, "/resources/foo/root/a:x") == Data([1]))
    #expect(try await read(fs, "/resources/foo/root/b:x/y") == Data([2]))
}

@Test func invocationFrameBoundaries() throws {
    for n in [0, 1, 255, 256, 4092] {
        let input = Data(repeating: 42, count: n)
        let frame = try InvocationFrame.encode(input)
        #expect(frame.count == 4096)
        #expect(try InvocationFrame.decode(frame) == input)
    }
    #expect(throws: FilesystemError.limitExceeded) { try InvocationFrame.encode(Data(repeating: 0, count: 4093)) }
    #expect(throws: InvocationError.invalidFrame) { try InvocationFrame.decode(Data(repeating: 0, count: 4095)) }
    var bad = Data(repeating: 0, count: 4096); bad[0] = 255; bad[1] = 255
    #expect(throws: InvocationError.invalidFrame) { try InvocationFrame.decode(bad) }
}

@Test func invocationOneShotAndIndependentHandles() async throws {
    let b = MergeBackend(1), fs = try VirtualFilesystem(mounts: [mount("a", b)], layout: .merged)
    let h = try await fs.open("/tools/run"), other = try await fs.open("/a/tools/run")
    #expect(await b.calls == 0)
    await #expect(throws: InvocationError.notReady) { try await fs.nextInvocationFrame(h) }
    let bytes = Data(repeating: 42, count: 4092)
    try await fs.appendInvocation(h, frame: InvocationFrame.encode(bytes))
    try await fs.appendInvocation(h, frame: InvocationFrame.encode(Data([9])))
    #expect(try await fs.runInvocation(h) == .json)
    await #expect(throws: InvocationError.alreadyStarted) { try await fs.runInvocation(h) }
    await #expect(throws: InvocationError.alreadyStarted) { try await fs.appendInvocation(h, frame: InvocationFrame.encode(Data())) }
    #expect(try InvocationFrame.decode(await fs.nextInvocationFrame(h)) == bytes)
    #expect(try InvocationFrame.decode(await fs.nextInvocationFrame(h)) == Data([9]))
    #expect(try InvocationFrame.decode(await fs.nextInvocationFrame(h)).isEmpty)
    #expect(try await fs.runInvocation(other) == .json)
    #expect(try InvocationFrame.decode(await fs.nextInvocationFrame(other)) == Data([1]))
    #expect(await b.calls == 2)
    try await fs.release(h)
    await #expect(throws: FilesystemError.invalidHandle) { try await fs.nextInvocationFrame(h) }
}

@Test func invocationBudgetFailureIsTerminalAndRefunded() async throws {
    let b = MergeBackend(1), fs = try VirtualFilesystem(mounts: [mount("a", b)],
        limits: .init(invocationBytes: 4), layout: .merged)
    let h = try await fs.open("/tools/run"), other = try await fs.open("/tools/run")
    try await fs.appendInvocation(h, frame: InvocationFrame.encode(Data([1, 2, 3])))
    await #expect(throws: FilesystemError.limitExceeded) { try await fs.appendInvocation(other, frame: InvocationFrame.encode(Data([1, 2]))) }
    await #expect(throws: FilesystemError.limitExceeded) { try await fs.runInvocation(h) }
    #expect(await b.calls == 1)
    await #expect(throws: InvocationError.alreadyStarted) { try await fs.runInvocation(h) }
    try await fs.appendInvocation(other, frame: InvocationFrame.encode(Data([1, 2])))
    #expect(try await fs.runInvocation(other) == .json)
    #expect(try InvocationFrame.decode(await fs.nextInvocationFrame(other)) == Data([1, 2]))
    let third = try await fs.open("/tools/run")
    try await fs.appendInvocation(third, frame: InvocationFrame.encode(Data([1, 2, 3, 4])))
    try await fs.release(third)
    #expect(await b.calls == 2)
}

@Test func closingRunningHandleCannotPublishOrDispatchAgain() async throws {
    let b = MergeBackend(1), fs = try VirtualFilesystem(mounts: [mount("a", b)],
        limits: .init(invocationBytes: 4), layout: .merged)
    let h = try await fs.open("/tools/run")
    try await fs.appendInvocation(h, frame: InvocationFrame.encode(Data([1, 2, 3, 4])))
    await b.hold()
    let task = Task { try await fs.runInvocation(h) }
    for _ in 0..<1000 {
        if await b.entered() { break }
        try await Task.sleep(for: .milliseconds(1))
    }
    guard await b.entered() else { task.cancel(); await b.resume(); Issue.record("no suspension"); return }
    await #expect(throws: InvocationError.alreadyStarted) { try await fs.runInvocation(h) }
    try await fs.release(h)
    let h2 = try await fs.open("/tools/run")
    await #expect(throws: FilesystemError.limitExceeded) { try await fs.appendInvocation(h2, frame: InvocationFrame.encode(Data([1]))) }
    await b.resume()
    await #expect(throws: FilesystemError.invalidHandle) { try await task.value }
    try await fs.appendInvocation(h2, frame: InvocationFrame.encode(Data([1, 2])))
    #expect(try await fs.runInvocation(h2) == .json)
    #expect(await b.calls == 2)
}
