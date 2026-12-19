// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

private func key(_ uri: String, mount: String = "a", kind: CatalogItem.Kind = .resource) -> SnapshotCache.Key {
    .init(mount: mount, kind: kind, uri: Data(uri.utf8))
}

@Test func cacheExpiryAdmissionAndEviction() throws {
    let now = ContinuousClock.now
    var c = SnapshotCache(policy: try .init(maximumEntries: 2, maximumBytes: 12, maximumTTL: .seconds(3)))
    let a = key("a"), b = key("b"), d = key("c")
    let bytes = Data([1, 2])
    let ticket = c.begin(a)
    c.finish(a, ticket: ticket, bytes: bytes, lifetime: .seconds(100), now: now)
    #expect(c.lookup(a, now: now.advanced(by: .seconds(2))) == bytes)
    #expect(c.lookup(a, now: now.advanced(by: .seconds(3))) == nil)
    let zero = c.begin(a)
    c.finish(a, ticket: zero, bytes: bytes, lifetime: .zero, now: now)
    #expect(c.lookup(a, now: now) == nil)
    for k in [a, b] {
        let t = c.begin(k); c.finish(k, ticket: t, bytes: bytes, lifetime: .seconds(1), now: now)
    }
    #expect(c.lookup(a, now: now) == bytes)
    let next = c.begin(d); c.finish(d, ticket: next, bytes: bytes, lifetime: .seconds(1), now: now)
    #expect(c.lookup(b, now: now) == nil)
    #expect(c.lookup(a, now: now) == bytes)
    #expect(c.lookup(d, now: now) == bytes)
    let big = c.begin(b); c.finish(b, ticket: big, bytes: Data(repeating: 0, count: 11), lifetime: .seconds(1), now: now)
    #expect(c.lookup(b, now: now) == nil)
    #expect(c.lookup(d, now: now) == bytes)
}

@Test func staleFetchCannotRepublishAndMountsAreIsolated() throws {
    let now = ContinuousClock.now
    var c = SnapshotCache(policy: try .init())
    let a = key("é"), other = key("é", mount: "b"), distinct = key("e\u{301}"), skill = key("é", kind: .skill)
    let old = c.begin(a), fresh = c.begin(a)
    c.finish(a, ticket: fresh, bytes: Data([2]), lifetime: .seconds(10), now: now)
    c.finish(a, ticket: old, bytes: Data([1]), lifetime: .seconds(10), now: now)
    #expect(c.lookup(a, now: now) == Data([2]))
    for k in [other, distinct, skill] {
        let t = c.begin(k); c.finish(k, ticket: t, bytes: Data([3]), lifetime: .seconds(10), now: now)
    }
    let inflight = c.begin(a)
    c.invalidate(mount: "a", uri: Data("é".utf8))
    c.finish(a, ticket: inflight, bytes: Data([9]), lifetime: .seconds(10), now: now)
    #expect(c.lookup(a, now: now) == nil)
    #expect(c.lookup(skill, now: now) == nil)
    #expect(c.lookup(distinct, now: now) == Data([3]))
    #expect(c.lookup(other, now: now) == Data([3]))
    c.invalidate(mount: "a")
    #expect(c.lookup(distinct, now: now) == nil)
    #expect(c.lookup(other, now: now) == Data([3]))
}

private actor CachedBackend: FilesystemBackend {
    var reads = 0, calls = 0
    var value = Data([1])
    let ttl: Duration?
    init(ttl: Duration?) { self.ttl = ttl }
    func set(_ n: UInt8) { value = Data([n]) }
    func readResource(uri: String) async throws -> Data { reads += 1; return value }
    func readSkill(uri: String) async throws -> Data { reads += 1; return value }
    func readSnapshot(uri: String, kind: CatalogItem.Kind) async throws -> ResourceSnapshot {
        reads += 1; return .init(bytes: value, cacheLifetime: ttl)
    }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput { calls += 1; value = Data([3]); return .init(bytes: Data(), isError: true) }
}

@Test func cacheAliasesOpenSnapshotsAndToolInvalidation() async throws {
    let b = CachedBackend(ttl: .seconds(30)), uri = "skill://demo/SKILL.md"
    let mount = Mount(name: "m", backend: b, items: [.init(kind: .skill, key: uri), .init(kind: .tool, key: "run")], allowedTools: [Data("run".utf8)])
    let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical, cache: .init())
    let a = "/m/skills/demo/SKILL.md", alias = "/m/resources/skill/demo/SKILL.md"
    let first = try await fs.open(a)
    await b.set(2)
    let second = try await fs.open(alias)
    #expect(await b.reads == 1)
    #expect(try await fs.read(second, offset: 0, count: 1) == Data([1]))
    try await fs.invalidate(mount: "m", uri: uri)
    let third = try await fs.open(a)
    #expect(try await fs.read(third, offset: 0, count: 1) == Data([2]))
    let result = try await fs.invoke("/m/tools/run", arguments: Data())
    #expect(result.isError)
    let fourth = try await fs.open(alias)
    #expect(try await fs.read(fourth, offset: 0, count: 1) == Data([3]))
    #expect(try await fs.read(first, offset: 0, count: 1) == Data([1]))
    #expect(await b.reads == 3)
    await fs.shutdown()
    await #expect(throws: FilesystemError.closed) { try await fs.invalidate(mount: "m") }
}

@Test func cacheRequiresBothOptIns() async throws {
    for ttl in [Optional<Duration>.none, .some(.seconds(30))] {
        let b = CachedBackend(ttl: ttl)
        let mount = Mount(name: "m", backend: b, items: [.init(kind: .resource, key: "foo://a")])
        let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical,
            cache: ttl == nil ? .init() : nil)
        let p = "/m/resources/foo/a"
        let h1 = try await fs.open(p)
        await b.set(2)
        let h2 = try await fs.open(p)
        #expect(try await fs.read(h1, offset: 0, count: 1) == Data([1]))
        #expect(try await fs.read(h2, offset: 0, count: 1) == Data([2]))
        #expect(await b.reads == 2)
    }
}

private actor RacingCacheBackend: FilesystemBackend {
    var reads = 0
    var current = Data([1])
    var hold = true
    var waiting: CheckedContinuation<Void, Never>?
    func entered() -> Bool { waiting != nil }
    func advance() { current = Data([2]); hold = false; waiting?.resume(); waiting = nil }
    func readResource(uri: String) async throws -> Data { current }
    func readSnapshot(uri: String, kind: CatalogItem.Kind) async throws -> ResourceSnapshot {
        let captured = current; reads += 1
        if hold { await withCheckedContinuation { waiting = $0 } }
        return .init(bytes: captured, cacheLifetime: .seconds(30))
    }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput { throw FilesystemError.denied }
}

@Test func invalidationDetachesSuspendedOpenFromCachePublication() async throws {
    let b = RacingCacheBackend(), uri = "foo://a", p = "/m/resources/foo/a"
    let fs = try VirtualFilesystem(mounts: [.init(name: "m", backend: b, items: [.init(kind: .resource, key: uri)])],
        layout: .hierarchical, cache: .init())
    let first = Task { try await fs.open(p) }
    for _ in 0..<1000 {
        if await b.entered() { break }
        try await Task.sleep(for: .milliseconds(1))
    }
    guard await b.entered() else {
        first.cancel(); await b.advance()
        Issue.record("backend read did not enter suspension"); return
    }
    try await fs.invalidate(mount: "m", uri: uri)
    await b.advance()
    let old = try await first.value, new = try await fs.open(p)
    #expect(try await fs.read(old, offset: 0, count: 1) == Data([1]))
    #expect(try await fs.read(new, offset: 0, count: 1) == Data([2]))
    #expect(await b.reads == 2)
}
