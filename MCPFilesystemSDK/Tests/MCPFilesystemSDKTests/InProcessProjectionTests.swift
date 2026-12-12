// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
import JSON
import MCPProtocol
import MCPClient
import MCPServer
import MCPInProcess
import MCPSkills
import MCPFilesystem
import MCPFilesystemSDK

private func json(_ text: String) throws -> JSON {
    try WireCodec.parse(Array(text.utf8), limits: .balanced).result
}

private actor Witness {
    private(set) var reads = 0
    private(set) var calls = 0
    func read() { reads += 1 }
    func call() { calls += 1 }
}

private let skillMarkdown = "---\nname: demo\ndescription: A demo skill\n---\nRead the reference.\n"
private let support = Data([0, 255, 42])
private let textURI = "resource://demo/text"
private let binaryURI = "resource://demo/binary"

/// All requests go through the public SDK Client -> InProcessSession -> Server.
/// No test-only transport or internal symbol is used.
private func withFixture(nested: Bool = false, _ body: (Client, Witness) async throws -> Void) async throws {
    let witness = Witness()
    let echo = ToolRegistration(definition: try json(#"{"name":"echo","inputSchema":{"type":"object"}}"#)) { input, _ in
        await witness.call()
        guard case .value(let value) = input else { throw CoreFailure.invalidInput }
        return .object(try JSONObject(members: [
            .init("resultType", value: .string("complete")),
            .init("content", value: .array([])),
            .init("structuredContent", value: value)
        ]))
    }
    let fail = ToolRegistration(definition: try json(#"{"name":"fail","inputSchema":{"type":"object"}}"#)) { _, _ in
        await witness.call()
        return try json(#"{"resultType":"complete","content":[{"type":"text","text":"fixture failure"}],"isError":true}"#)
    }
    let text = ResourceProvider(definition: try json(#"{"uri":"resource://demo/text","name":"text","mimeType":"text/plain"}"#)) { _, _ in
        await witness.read()
        return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/text","text":"Hello MCPFS"}]}"#)
    }
    let binary = ResourceProvider(definition: try json(#"{"uri":"resource://demo/binary","name":"binary","mimeType":"application/octet-stream"}"#)) { _, _ in
        await witness.read()
        return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/binary","blob":"AP8q"}]}"#)
    }
    var outerFiles = [
        SkillFile(path: "SKILL.md", text: skillMarkdown),
        SkillFile(path: "references/data.bin", contents: Array(support))
    ]
    let nestedFiles = [
        SkillFile(path: "SKILL.md", text: "---\nname: inner\ndescription: A nested skill\n---\nInner.\n"),
        SkillFile(path: "data.bin", contents: Array(support))
    ]
    if nested {
        outerFiles += nestedFiles.map { SkillFile(path: "inner/" + $0.path, contents: $0.contents, mimeType: $0.mimeType) }
    }
    var sources = [SkillSource(path: "demo", files: outerFiles)]
    if nested { sources.append(SkillSource(path: "demo/inner", files: nestedFiles)) }
    let skills = try SkillCatalog(sources, configuration: SkillCatalogConfiguration(pageSize: 1))
    let server = try await Server.make(info: json(#"{"name":"mcpfs-fixture","version":"1"}"#),
        catalog: ServerCatalog(tools: [echo, fail], resources: [text, binary] + skills.resources(),
            extensions: [skills.registration()]),
        cursors: CursorProtector(keys: [.init(identifier: ScalarText("mcpfs"), material: Data(repeating: 1, count: 32))],
            active: ScalarText("mcpfs"), clock: { 1000 }),
        configuration: ServerConfiguration(pageEntries: 1))
    let principal = VerifiedPrincipal(subject: ScalarText("mcpfs"), issuer: ScalarText("host"),
        resource: ScalarText("local"), scopes: [])
    let session = try InProcessSession(server: server, principal: principal)
    do {
        try await body(Client(transport: session), witness)
        try await session.close()
    } catch {
        try await session.close()
        throw error
    }
}

private func path(_ fs: VirtualFilesystem, _ folder: String, _ key: String) async throws -> String {
    let entries = try await fs.list("/demo/" + folder)
    return try #require(entries.first(where: { $0.remoteKey?.utf8.elementsEqual(key.utf8) == true })?.path)
}

private func read(_ fs: VirtualFilesystem, _ path: String) async throws -> Data {
    let handle = try await fs.open(path)
    let bytes = try await fs.read(handle, offset: 0, count: Int.max)
    try await fs.release(handle)
    return bytes
}

@Test func realSDKResourceAndSkillProjection() async throws {
    try await withFixture { client, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, tools: true, skills: true))
        let fs = try VirtualFilesystem(mounts: [mount])
        #expect(try await fs.list("/demo/resources").count == 2)
        #expect(try await fs.list("/demo/tools").count == 2)
        #expect(try await fs.list("/demo/skills").count == 2)
        #expect(await witness.reads == 0)
        #expect(await witness.calls == 0)
        let text = try await path(fs, "resources", textURI)
        let binary = try await path(fs, "resources", binaryURI)
        #expect(try await read(fs, text) == Data("Hello MCPFS".utf8))
        #expect(try await read(fs, binary) == support)
        let rootURI = "skill://demo/SKILL.md"
        let root = try await path(fs, "skills", rootURI)
        let file = try await path(fs, "skills", "skill://demo/references/data.bin")
        #expect(try await read(fs, root) == Data(skillMarkdown.utf8))
        #expect(try await read(fs, file) == support)
        await #expect(throws: FilesystemError.denied) { try await mount.backend.readResource(uri: rootURI) }
        await #expect(throws: FilesystemError.denied) { try await mount.backend.readSkill(uri: textURI) }
        #expect(await witness.reads == 2)
        #expect(await witness.calls == 0)
        await fs.shutdown()
        await #expect(throws: FilesystemError.closed) { try await fs.open(root) }
    }
}

@Test func realSDKExplicitToolExecutionAndExactJSON() async throws {
    try await withFixture { client, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(tools: true, allowedTools: [Data("echo".utf8)]))
        let fs = try VirtualFilesystem(mounts: [mount])
        let echo = try await path(fs, "tools", "echo")
        let fail = try await path(fs, "tools", "fail")
        let metadata = try await read(fs, echo)
        let definition = try WireCodec.parse(Array(metadata), limits: .balanced).result
        #expect(definition.objectValue?["name"]?.stringValue == "echo")
        #expect(await witness.calls == 0)
        await #expect(throws: FilesystemError.denied) { try await fs.invoke(fail, arguments: Data("{}".utf8)) }
        await #expect(throws: FilesystemError.denied) { try await mount.backend.callTool(name: "fail", arguments: Data("{}".utf8)) }
        await #expect(throws: SDKProjectionError.invalidArguments) { try await fs.invoke(echo, arguments: Data("[]".utf8)) }
        #expect(await witness.calls == 0)
        let result = try await fs.invoke(echo, arguments: Data(#"{"n":9007199254740993}"#.utf8))
        let raw = try WireCodec.parse(Array(result.bytes), limits: .balanced).result
        #expect(!result.isError)
        #expect(raw.objectValue?["resultType"]?.stringValue == "complete")
        #expect(try raw.objectValue?["structuredContent"]?.objectValue?["n"]?.numberValue?.integer(as: Int64.self) == 9007199254740993)
        #expect(await witness.calls == 1)
        await fs.shutdown()
    }
}

@Test func realSDKToolErrorIsNotTransportFailure() async throws {
    try await withFixture { client, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(tools: true, allowedTools: [Data("fail".utf8)]))
        let fs = try VirtualFilesystem(mounts: [mount])
        let output = try await fs.invoke(path(fs, "tools", "fail"), arguments: Data("{}".utf8))
        #expect(output.isError)
        let raw = try WireCodec.parse(Array(output.bytes), limits: .balanced).result
        #expect(raw.objectValue?["isError"]?.booleanValue == true)
        #expect(await witness.calls == 1)
        await fs.shutdown()
    }
}

@Test func realSDKDiscoveryLimitsAndDefaultDeny() async throws {
    try await withFixture { client, witness in
        // No listing is exposed by default, even with a capable authenticated server.
        let empty = try await SDKFilesystemBackend.discover(name: "demo", client: client, policy: .init())
        #expect(empty.items.isEmpty)
        // The server's page size is one. One admitted page cannot yield a complete two-tool listing.
        await #expect(throws: FilesystemError.limitExceeded) {
            try await SDKFilesystemBackend.discover(name: "demo", client: client,
                policy: .init(tools: true, maximumPages: 1))
        }
        #expect(await witness.reads == 0)
        #expect(await witness.calls == 0)
    }
}

@Test func realSDKHierarchicalNestedSkillProjection() async throws {
    try await withFixture(nested: true) { client, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, tools: true, skills: true))
        let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical)
        let root = "/demo/skills/demo/inner/SKILL.md"
        let alias = "/demo/resources/skill/demo/inner/SKILL.md"
        let expected = Data("---\nname: inner\ndescription: A nested skill\n---\nInner.\n".utf8)
        #expect(try await fs.lookup(root).kind == .skill)
        #expect(try await fs.lookup(alias).kind == .skill)
        #expect(try await read(fs, root) == expected)
        #expect(try await read(fs, alias) == expected)
        #expect(try await read(fs, "/demo/skills/demo/inner/data.bin") == support)
        #expect(try await read(fs, "/demo/resources/skill/demo/inner/data.bin") == support)
        #expect(try await fs.search("nested", kinds: [.skill]).map(\.path) == [root])
        #expect(try await fs.search("inner", kinds: [.skill]).map(\.path) == [root])
        await #expect(throws: FilesystemError.denied) {
            try await mount.backend.readResource(uri: "skill://demo/inner/SKILL.md")
        }
        #expect(await witness.reads == 0)
        #expect(await witness.calls == 0)
        await fs.shutdown()
    }
}

@Test func realSDKMergedHandleInvocationExactInteger() async throws {
    try await withFixture { client, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(tools: true, allowedTools: [Data("echo".utf8)]))
        let fs = try VirtualFilesystem(mounts: [mount], layout: .merged, hashing: .sdkSHA256)
        let handle = try await fs.open("/tools/echo")
        #expect(await witness.calls == 0)
        let argument = Data(#"{"n":9007199254740993}"#.utf8)
        try await fs.appendInvocation(handle, frame: InvocationFrame.encode(argument))
        #expect(await witness.calls == 0)
        #expect(try await fs.runInvocation(handle) == .json)
        let payload = try InvocationFrame.decode(await fs.nextInvocationFrame(handle))
        let raw = try WireCodec.parse(Array(payload), limits: .balanced).result
        #expect(try raw.objectValue?["n"]?.numberValue?.integer(as: Int64.self) == 9007199254740993)
        #expect(try InvocationFrame.decode(await fs.nextInvocationFrame(handle)).isEmpty)
        await #expect(throws: InvocationError.alreadyStarted) { try await fs.runInvocation(handle) }
        #expect(await witness.calls == 1)
        try await fs.release(handle)
        await fs.shutdown()
    }
}
