// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import MCPFilesystem

private actor ProjectionBackend: FilesystemBackend {
    var reads: [Data] = [], skillReads: [Data] = [], calls: [Data] = []
    func readResource(uri: String) async throws -> Data { reads.append(Data(uri.utf8)); return Data(uri.utf8) }
    func readSkill(uri: String) async throws -> Data { skillReads.append(Data(uri.utf8)); return Data(uri.utf8) }
    func callTool(name: String, arguments: Data) async throws -> ToolOutput { calls.append(Data(name.utf8)); return .init(bytes: arguments, isError: false) }
}

@Test(arguments: [
    ("foo://a/b/c", ["foo", "a", "b", "c"]),
    ("file:///tmp/x", ["file", "~empty", "tmp", "x"]),
    ("foo:a/b", ["foo", "~opaque", "a", "b"]),
    ("foo://a//b/", ["foo", "a", "~empty", "b", "~empty"]),
    ("foo://a/../.", ["foo", "a", "%2E%2E", "%2E"]),
    ("foo://a/%2F~value", ["foo", "a", "%252F%7Evalue"]),
    ("foo://a/b?q=x#z", ["foo", "a", "b~suffix%3Fq%3Dx%23z"]),
    ("foo://", ["foo", "~empty"]),
    ("raw/name", ["~raw", "raw%2Fname"]),
    ("foo://a/é", ["foo", "a", "%C3%A9"]),
    ("foo://a/e\u{301}", ["foo", "a", "e%CC%81"]),
    ("foo://a?", ["foo", "a~suffix%3F"])
]) func referenceDerivedURIPaths(vector: (String, [String])) throws {
    #expect(try NamespaceProjection.uriComponents(vector.0) == vector.1)
}

@Test func boundedComponentsAndReservedNames() throws {
    #expect(try NamespaceProjection.component("") == "~empty")
    #expect(try NamespaceProjection.component(".") == "%2E")
    #expect(try NamespaceProjection.component("..") == "%2E%2E")
    #expect(try NamespaceProjection.component("~empty") == "%7Eempty")
    #expect(try NamespaceProjection.component("A_B-0.txt") == "A_B-0.txt")
    #expect(try NamespaceProjection.component(String(repeating: "%", count: 85)).utf8.count == 255)
    #expect(throws: FilesystemError.limitExceeded) { try NamespaceProjection.component(String(repeating: "%", count: 86)) }
    #expect(throws: FilesystemError.limitExceeded) { try NamespaceProjection.component(String(repeating: "a", count: 256)) }
    #expect(throws: FilesystemError.limitExceeded) { try NamespaceProjection.uriComponents("x://" + String(repeating: "a/", count: 2000)) }
}

@Test func hierarchyAndVerifiedAliases() async throws {
    let b = ProjectionBackend(), uri = "skill://demo/SKILL.md"
    let items: [CatalogItem] = [.init(kind: .resource, key: "foo://a/b"),
        .init(kind: .resource, key: "foo://a/b/c"), .init(kind: .skill, key: uri),
        .init(kind: .skill, key: "skill://demo/references/guide.txt"),
        .init(kind: .tool, key: "run/now", metadata: Data("schema".utf8))]
    let fs = try VirtualFilesystem(mounts: [.init(name: "demo", backend: b, items: items,
        allowedTools: [Data("run/now".utf8)])], layout: .hierarchical)
    let dir = "/demo/resources/foo/a/b"
    #expect(try await fs.lookup(dir).kind == .directory)
    #expect(try await fs.list(dir).map(\.path) == [dir + "/c", dir + "/~value"])
    #expect(try await fs.lookup(dir + "/~value").remoteKey == "foo://a/b")
    #expect(try await fs.lookup("/demo/skills/demo/references/guide.txt").kind == .skill)
    let aliases = ["/demo/skills/demo/SKILL.md", "/demo/resources/skill/demo/SKILL.md"]
    for path in aliases {
        #expect(try await fs.lookup(path).kind == .skill)
        let h = try await fs.open(path)
        #expect(try await fs.read(h, offset: 0, count: 100) == Data(uri.utf8))
        try await fs.release(h)
    }
    #expect(await b.reads.isEmpty)
    #expect(await b.skillReads == [Data(uri.utf8), Data(uri.utf8)])
    let path = "/demo/tools/run%2Fnow"
    let handle = try await fs.open(path)
    #expect(try await fs.read(handle, offset: 0, count: 20) == Data("schema".utf8))
    #expect(await b.calls.isEmpty)
    _ = try await fs.invoke(path, arguments: Data())
    #expect(await b.calls == [Data("run/now".utf8)])
}

@Test func hierarchyOrderAndCollisionBudget() async throws {
    let b = ProjectionBackend()
    let a: [CatalogItem] = [.init(kind: .resource, key: "foo://a"), .init(kind: .resource, key: "foo://a/b"), .init(kind: .resource, key: "foo://a/~value")]
    let fs1 = try VirtualFilesystem(mounts: [.init(name: "m", backend: b, items: a)], layout: .hierarchical)
    let fs2 = try VirtualFilesystem(mounts: [.init(name: "m", backend: b, items: Array(a.reversed()))], layout: .hierarchical)
    let path = "/m/resources/foo/a"
    #expect(try await fs1.list(path) == fs2.list(path))
    #expect(try await fs1.lookup(path + "/%7Evalue").remoteKey == "foo://a/~value")
    #expect(try await fs1.lookup(path + "/~value").remoteKey == "foo://a")
    #expect(throws: FilesystemError.duplicateIdentity) {
        try VirtualFilesystem(mounts: [.init(name: "m", backend: b, items: [
            .init(kind: .resource, key: "skill://a/SKILL.md"), .init(kind: .skill, key: "skill://a/SKILL.md")])], layout: .hierarchical)
    }
    #expect(throws: FilesystemError.limitExceeded) {
        try VirtualFilesystem(mounts: [.init(name: "m", backend: b, items: a)], limits: .init(catalogEntries: 5), layout: .hierarchical)
    }
    #expect(throws: FilesystemError.limitExceeded) {
        try VirtualFilesystem(mounts: [.init(name: "m", backend: b, items: a)], limits: .init(catalogBytes: 30), layout: .hierarchical)
    }
}

@Test func localSearchUsesAdvertisedMetadataAndCanonicalSkillPath() async throws {
    let b = ProjectionBackend()
    let items: [CatalogItem] = [
        .init(kind: .resource, key: "foo://a/x", displayName: "Guide", summary: "Streaming Reference"),
        .init(kind: .tool, key: "find", displayName: "Find", summary: "Search streaming docs"),
        .init(kind: .skill, key: "skill://demo/SKILL.md", displayName: "demo", summary: "Streaming skill"),
        .init(kind: .skill, key: "skill://demo/support.txt", summary: "streaming")]
    let fs = try VirtualFilesystem(mounts: [.init(name: "m", backend: b, items: items)], layout: .hierarchical)
    #expect(try await fs.search("STREAMING").map(\.path) == ["/m/resources/foo/a/x", "/m/skills/demo/SKILL.md", "/m/tools/find"])
    #expect(try await fs.search("stream", kinds: [.tool]).map(\.path) == ["/m/tools/find"])
    #expect(try await fs.search("absent").isEmpty)
    #expect(await b.reads.isEmpty)
    #expect(await b.skillReads.isEmpty)
    #expect(await b.calls.isEmpty)
}
