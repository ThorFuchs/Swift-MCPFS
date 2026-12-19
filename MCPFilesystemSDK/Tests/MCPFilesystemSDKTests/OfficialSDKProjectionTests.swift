// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
import MCP
import MCPFilesystem
import MCPFilesystemSDK

actor Witness {
    private(set) var reads = 0
    private(set) var calls = 0
    func read() { reads += 1 }
    func call() { calls += 1 }
}

let skillMarkdown = "---\nname: demo\ndescription: A demo skill\n---\nRead the reference.\n"
let innerMarkdown = "---\nname: inner\ndescription: A nested skill\n---\nInner.\n"
let support = Data([0, 255, 42])
let textURI = "resource://demo/text"
let binaryURI = "resource://demo/binary"

struct FixtureOptions {
    var nested = false
    var pagedTools = false
    var handshakeOnly = false
    var subscribe = false
    var dynamicSkill = false
    var multiPart = false
    var template = false
}

/// A real official `Server`, connected to a real official `Client` over the
/// SDK's `InMemoryTransport`. No test-only seam of the adapter is used.
func withFixture(_ options: FixtureOptions = .init(),
                 _ body: (Client, Server, Witness) async throws -> Void) async throws {
    let witness = Witness()
    let versions = options.handshakeOnly ? Version.handshake : Version.stateless + Version.handshake
    let server = Server(name: "mcpfs-fixture", version: "1",
        capabilities: .init(resources: .init(subscribe: options.subscribe, listChanged: options.subscribe),
                            tools: .init()),
        configuration: .init(protocolVersions: versions))
    await server.addResource(Resource(name: "text", uri: textURI, mimeType: "text/plain")) { _ in
        await witness.read()
        return .init(contents: [.text("Hello MCPFS", uri: textURI)])
    }
    await server.addResource(Resource(name: "binary", uri: binaryURI, mimeType: "application/octet-stream")) { _ in
        await witness.read()
        return .init(contents: [.binary(support, uri: binaryURI)])
    }
    if options.multiPart {
        await server.addResource(Resource(name: "pair", uri: "resource://demo/pair")) { _ in
            await witness.read()
            return .init(contents: [.text("a/b \"q\"", uri: "resource://demo/pair", mimeType: "text/plain"),
                                    .binary(support, uri: "resource://demo/pair")])
        }
    }
    if options.template {
        _ = try await server.addResourceTemplate(.init(uriTemplate: "resource://demo/items/{id}", name: "item",
                                                       description: "One item")) { uri, variables, _ in
            await witness.read()
            return .init(contents: [.text("item " + (variables["id"] ?? "?"), uri: uri)])
        }
    }
    await server.addTool(Tool(name: "echo", description: "Echo arguments")) { arguments, _ in
        await witness.call()
        return .init(content: [], structuredContent: .object(arguments))
    }
    await server.addTool(Tool(name: "fail")) { _, _ in
        await witness.call()
        return .init(content: [.text("fixture failure")], isError: true)
    }
    await server.addTool(Tool(name: "say")) { _, _ in
        await witness.call()
        return .init(content: [.text("hello\nworld")])
    }
    await server.addTool(Tool(name: "pair")) { _, _ in
        await witness.call()
        return .init(content: [.text("one"), .text("two")])
    }
    if options.subscribe && options.handshakeOnly {
        // The application owns resources/subscribe at handshake revisions.
        await server.setHandler(for: SubscribeToResource.self) { _, _ in .init() }
    }
    if options.pagedTools {
        let tools = [Tool(name: "echo"), Tool(name: "fail")]
        await server.setHandler(for: ListTools.self) { parameters, _ in
            let index = parameters.cursor.flatMap(Int.init) ?? 0
            return .init(tools: [tools[index]], nextCursor: index + 1 < tools.count ? String(index + 1) : nil)
        }
    }
    var outer: [String: Data] = ["SKILL.md": Data(skillMarkdown.utf8), "references/data.bin": support]
    let nested: [String: Data] = ["SKILL.md": Data(innerMarkdown.utf8), "data.bin": support]
    var packages: [SkillPackage] = []
    if options.nested { for (path, bytes) in nested { outer["inner/" + path] = bytes } }
    packages.append(try SkillPackage(path: "demo", files: outer))
    if options.nested { packages.append(try SkillPackage(path: "demo/inner", files: nested)) }
    if options.dynamicSkill {
        await server.serveSkills(from: DynamicCatalog(fixed: InMemorySkillCatalog(packages, pageSize: 1)))
    } else {
        await server.serveSkills(from: InMemorySkillCatalog(packages, pageSize: 1))
    }
    let (clientTransport, serverTransport) = InMemoryTransport.makePair()
    try await server.start(transport: serverTransport)
    let client = Client(name: "mcpfs", version: "1")
    try await client.connect(transport: clientTransport)
    do {
        try await body(client, server, witness)
    } catch {
        await client.disconnect()
        await server.stop()
        throw error
    }
    await client.disconnect()
    await server.stop()
}

func path(_ fs: VirtualFilesystem, _ folder: String, _ key: String, mount: String = "demo") async throws -> String {
    let entries = try await fs.list("/\(mount)/" + folder)
    return try #require(entries.first(where: { $0.remoteKey?.utf8.elementsEqual(key.utf8) == true })?.path)
}

func read(_ fs: VirtualFilesystem, _ path: String) async throws -> Data {
    let handle = try await fs.open(path)
    let bytes = try await fs.read(handle, offset: 0, count: Int.max)
    try await fs.release(handle)
    return bytes
}

func object(_ data: Data) throws -> [String: Value] {
    try JSONDecoder().decode([String: Value].self, from: data)
}

@Test func resourceAndSkillProjection() async throws {
    try await withFixture { client, _, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, tools: true, skills: true))
        let fs = try VirtualFilesystem(mounts: [mount])
        #expect(try await fs.list("/demo/resources").count == 2)
        #expect(try await fs.list("/demo/tools").count == 4)
        #expect(try await fs.list("/demo/skills").count == 2)
        #expect(await witness.reads == 0)
        #expect(await witness.calls == 0)
        #expect(try await read(fs, path(fs, "resources", textURI)) == Data("Hello MCPFS".utf8))
        #expect(try await read(fs, path(fs, "resources", binaryURI)) == support)
        let rootURI = "skill://demo/SKILL.md"
        let root = try await path(fs, "skills", rootURI)
        #expect(try await read(fs, root) == Data(skillMarkdown.utf8))
        #expect(try await read(fs, path(fs, "skills", "skill://demo/references/data.bin")) == support)
        await #expect(throws: FilesystemError.denied) { try await mount.backend.readResource(uri: rootURI) }
        await #expect(throws: FilesystemError.denied) { try await mount.backend.readSkill(uri: textURI) }
        await #expect(throws: FilesystemError.notTool) {
            try await mount.backend.readSnapshot(uri: "echo", kind: .tool)
        }
        #expect(await witness.reads == 2)
        #expect(await witness.calls == 0)
        await fs.shutdown()
        await #expect(throws: FilesystemError.closed) { try await fs.open(root) }
    }
}

@Test func explicitToolExecutionAndExactInteger() async throws {
    try await withFixture { client, _, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(tools: true, allowedTools: [Data("echo".utf8)]))
        let fs = try VirtualFilesystem(mounts: [mount])
        let echo = try await path(fs, "tools", "echo")
        let fail = try await path(fs, "tools", "fail")
        let definition = try object(await read(fs, echo))
        #expect(definition["name"]?.stringValue == "echo")
        #expect(definition["description"]?.stringValue == "Echo arguments")
        #expect(await witness.calls == 0)
        await #expect(throws: FilesystemError.denied) { try await fs.invoke(fail, arguments: Data("{}".utf8)) }
        await #expect(throws: FilesystemError.denied) {
            try await mount.backend.callTool(name: "fail", arguments: Data("{}".utf8))
        }
        await #expect(throws: SDKProjectionError.invalidArguments) { try await fs.invoke(echo, arguments: Data("[]".utf8)) }
        await #expect(throws: SDKProjectionError.invalidArguments) { try await fs.invoke(echo, arguments: Data("{".utf8)) }
        #expect(await witness.calls == 0)
        let result = try await fs.invoke(echo, arguments: Data(#"{"n":9007199254740993}"#.utf8))
        #expect(!result.isError)
        #expect(try object(result.bytes)["structuredContent"]?.objectValue?["n"] == .int(9007199254740993))
        #expect(await witness.calls == 1)
        await fs.shutdown()
    }
}

@Test func toolErrorIsNotTransportFailure() async throws {
    try await withFixture { client, _, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(tools: true, allowedTools: [Data("fail".utf8)]))
        let fs = try VirtualFilesystem(mounts: [mount])
        let output = try await fs.invoke(path(fs, "tools", "fail"), arguments: Data("{}".utf8))
        #expect(output.isError)
        #expect(try object(output.bytes)["isError"] == .bool(true))
        #expect(output.projection?.status == .error)
        #expect(output.projection?.bytes == output.bytes)
        #expect(await witness.calls == 1)
        await fs.shutdown()
    }
}

@Test func toolProjectionSelection() async throws {
    try await withFixture { client, _, _ in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(tools: true, allowedTools: Set(["echo", "say", "pair"].map { Data($0.utf8) })))
        let say = try await mount.backend.callTool(name: "say", arguments: Data("{}".utf8))
        #expect(say.projection?.status == .text)
        #expect(say.projection?.bytes == Data(#""hello\nworld""#.utf8))
        let pair = try await mount.backend.callTool(name: "pair", arguments: Data("{}".utf8))
        #expect(pair.projection?.status == .json)
        let blocks = try JSONDecoder().decode([Value].self, from: try #require(pair.projection?.bytes))
        #expect(blocks.count == 2)
        let echo = try await mount.backend.callTool(name: "echo", arguments: Data(#"{"a":[1,"x"]}"#.utf8))
        #expect(echo.projection?.status == .json)
        #expect(echo.projection?.bytes == Data(#"{"a":[1,"x"]}"#.utf8))
    }
}

@Test func discoveryLimitsAndDefaultDeny() async throws {
    var options = FixtureOptions(); options.pagedTools = true
    try await withFixture(options) { client, _, witness in
        let empty = try await SDKFilesystemBackend.discover(name: "demo", client: client, policy: .init())
        #expect(empty.items.isEmpty)
        // Two tool pages cannot complete within one admitted page.
        await #expect(throws: FilesystemError.limitExceeded) {
            try await SDKFilesystemBackend.discover(name: "demo", client: client, policy: .init(tools: true, maximumPages: 1))
        }
        let paged = try await SDKFilesystemBackend.discover(name: "demo", client: client, policy: .init(tools: true))
        #expect(paged.items.map(\.key) == ["echo", "fail"])
        for bad in ["", "Demo", "a/b", String(repeating: "a", count: 65)] {
            await #expect(throws: FilesystemError.invalidCatalog) {
                try await SDKFilesystemBackend.discover(name: bad, client: client, policy: .init())
            }
        }
        await #expect(throws: FilesystemError.invalidCatalog) {
            try await SDKFilesystemBackend.discover(name: "demo", client: client, policy: .init(),
                limits: .init(fileBytes: 0))
        }
        // Resource options need resource exposure; dynamic skills need skill exposure.
        await #expect(throws: FilesystemError.denied) {
            try await SDKFilesystemBackend.discover(name: "demo", client: client,
                policy: .init(resourceOptions: .init(watchURIs: [textURI])))
        }
        await #expect(throws: FilesystemError.denied) {
            try await SDKFilesystemBackend.discover(name: "demo", client: client,
                policy: .init(resources: true, resourceOptions: .init(dynamicSkills: true)))
        }
        #expect(await witness.reads == 0)
        #expect(await witness.calls == 0)
    }
}

@Test func disconnectedClientIsRefused() async throws {
    let client = Client(name: "mcpfs", version: "1")
    await #expect(throws: SDKProjectionError.notConnected) {
        try await SDKFilesystemBackend.discover(name: "demo", client: client, policy: .init())
    }
}

@Test func hierarchicalNestedSkillProjection() async throws {
    var options = FixtureOptions(); options.nested = true
    try await withFixture(options) { client, _, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, tools: true, skills: true))
        let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical)
        let root = "/demo/skills/demo/inner/SKILL.md"
        let alias = "/demo/resources/skill/demo/inner/SKILL.md"
        let expected = Data(innerMarkdown.utf8)
        #expect(try await fs.lookup(root).kind == .skill)
        #expect(try await fs.lookup(alias).kind == .skill)
        #expect(try await read(fs, root) == expected)
        #expect(try await read(fs, alias) == expected)
        #expect(try await read(fs, "/demo/skills/demo/inner/data.bin") == support)
        #expect(try await fs.search("nested", kinds: [.skill]).map(\.path) == [root])
        await #expect(throws: FilesystemError.denied) {
            try await mount.backend.readResource(uri: "skill://demo/inner/SKILL.md")
        }
        #expect(await witness.reads == 0)
        await fs.shutdown()
    }
}

@Test func mergedHandleInvocationExactInteger() async throws {
    try await withFixture { client, _, witness in
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(tools: true, allowedTools: [Data("echo".utf8)]))
        let fs = try VirtualFilesystem(mounts: [mount], layout: .merged, hashing: .sdkSHA256)
        let handle = try await fs.open("/tools/echo")
        try await fs.appendInvocation(handle, frame: InvocationFrame.encode(Data(#"{"n":9007199254740993}"#.utf8)))
        #expect(await witness.calls == 0)
        #expect(try await fs.runInvocation(handle) == .json)
        let payload = try InvocationFrame.decode(await fs.nextInvocationFrame(handle))
        #expect(try object(payload)["n"] == .int(9007199254740993))
        #expect(try InvocationFrame.decode(await fs.nextInvocationFrame(handle)).isEmpty)
        await #expect(throws: InvocationError.alreadyStarted) { try await fs.runInvocation(handle) }
        #expect(await witness.calls == 1)
        try await fs.release(handle)
        await fs.shutdown()
    }
}

@Test func handshakeOnlyServerMounts() async throws {
    var options = FixtureOptions(); options.handshakeOnly = true
    try await withFixture(options) { client, _, witness in
        #expect(await client.connectionInfo?.isStateless == false)
        let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
            policy: .init(resources: true, tools: true, skills: true, allowedTools: [Data("echo".utf8)]))
        let fs = try VirtualFilesystem(mounts: [mount])
        #expect(try await read(fs, path(fs, "resources", textURI)) == Data("Hello MCPFS".utf8))
        #expect(try await read(fs, path(fs, "skills", "skill://demo/SKILL.md")) == Data(skillMarkdown.utf8))
        let output = try await fs.invoke(path(fs, "tools", "echo"), arguments: Data(#"{"k":"v"}"#.utf8))
        #expect(output.projection?.bytes == Data(#"{"k":"v"}"#.utf8))
        #expect(await witness.reads == 1)
        #expect(await witness.calls == 1)
        await fs.shutdown()
    }
}

@Test func sdkCryptoProviderMatchesIndependentDigest() throws {
    let name = String(repeating: "a", count: 256)
    #expect(try NamespaceProjection.component(name, hashing: .sdkSHA256)
        == "~sha256-02d7160d77e18c6447be80c2e355c7ed4388545271702c50253b0914c65ce5fe")
}
