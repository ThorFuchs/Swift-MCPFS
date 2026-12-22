// SPDX-License-Identifier: Apache-2.0
import Foundation
import Hummingbird
import HummingbirdCore
import Logging
import MCP
import MCPHTTPEndpoint
import MCPHummingbird
import NIOCore
import ServiceLifecycle

/// The official MCP server type; Hummingbird also exports a `Server`.
typealias MCPServer = MCP.Server

/// What a fixture server observed.
actor Witness {
    var reads = 0, calls = 0, handoffs = 0, finalizes = 0
    func read() { reads += 1 }
    func nextReadVersion() -> Int { reads += 1; return reads }
    func call() { calls += 1 }
    func handoff() { handoffs += 1 }
    func finalize() { finalizes += 1 }
    func counts() -> [Int] { [reads, calls, handoffs, finalizes] }
}

/// The servers an endpoint created, so a test can notify their clients.
actor ServerRegistry {
    private var servers: [MCPServer] = []
    func add(_ server: MCPServer) { servers.append(server) }
    func notify<N: MCP.Notification>(_ message: Message<N>) async throws {
        for server in servers { try? await server.notify(message) }
    }
}

struct FixtureOptions: Sendable {
    /// Multi-part text resource, a binary resource, a template and catalog list changes.
    var p03 = false
    /// A versioned text resource with a 30 s TTL and resource subscriptions.
    var dCache = false
    /// One dynamic skill with a supporting file.
    var dSkill = false
}

let dSkillMarkdown = "---\nname: dynamic\ndescription: Dynamic fixture\n---\nDynamic data.\n"

/// Serves `skill://dynamic/SKILL.md` and `skill://dynamic/references/data.bin` as a dynamic skill.
struct DynamicSkillCatalog: SkillCatalog {
    var supportsDirectoryRead: Bool { true }
    static let skill = Skill(uri: "skill://dynamic/SKILL.md",
                             frontmatter: ["name": "dynamic", "description": "Dynamic fixture"], resources: .dynamic)

    func listSkills(cursor: String?, context: MCPServer.HandlerContext) async throws -> ListSkills.Result {
        .init(skills: [Self.skill])
    }
    func skill(uri: String, context: MCPServer.HandlerContext) async throws -> Skill? {
        uri == Self.skill.uri ? Self.skill : nil
    }
    func readResource(uri: String, context: MCPServer.HandlerContext) async throws -> ReadResource.Result? {
        switch uri {
        case Self.skill.uri: .init(contents: [.text(dSkillMarkdown, uri: uri, mimeType: "text/markdown")])
        case "skill://dynamic/references/data.bin": .init(contents: [.binary(Data([0, 255, 42]), uri: uri)])
        default: nil
        }
    }
    func readDirectory(uri: String, cursor: String?, context: MCPServer.HandlerContext) async throws
        -> ReadResourceDirectory.Result? {
        switch uri {
        case "skill://dynamic", "skill://dynamic/":
            .init(resources: [
                Resource(name: "SKILL.md", uri: Self.skill.uri, mimeType: "text/markdown"),
                Resource(name: "references", uri: "skill://dynamic/references",
                         mimeType: ReadResourceDirectory.directoryMIMEType),
            ])
        case "skill://dynamic/references", "skill://dynamic/references/":
            .init(resources: [Resource(name: "data.bin", uri: "skill://dynamic/references/data.bin")])
        default: nil
        }
    }
}

func makeServer(_ witness: Witness, _ options: FixtureOptions) async throws -> MCPServer {
    let server = MCPServer(name: "runtime-binding", version: "1",
        capabilities: .init(resources: .init(subscribe: options.dCache, listChanged: options.p03), tools: .init()))
    let text = "resource://demo/text"
    await server.addResource(Resource(name: "text", uri: text, mimeType: "text/plain")) { _ in
        if options.dCache {
            let version = await witness.nextReadVersion()
            return .init(contents: [.text("version \(version)", uri: text)], timeToLive: .seconds(30))
        }
        await witness.read()
        if options.p03 {
            return .init(contents: [.text("first", uri: text, mimeType: "text/plain"),
                                    .binary(Data([0, 255, 42]), uri: "resource://demo/binary",
                                            mimeType: "application/octet-stream"),
                                    .text("last", uri: text)])
        }
        return .init(contents: [.text("Hello MCPFS", uri: text)])
    }
    if options.p03 {
        await server.addResource(Resource(name: "binary", uri: "resource://demo/binary",
                                          mimeType: "application/octet-stream")) { _ in
            await witness.read()
            return .init(contents: [.binary(Data([0, 255, 42]), uri: "resource://demo/binary")])
        }
        _ = try await server.addResourceTemplate(.init(uriTemplate: "resource://demo/items/{id}", name: "item")) { uri, _, _ in
            await witness.read()
            return .init(contents: [.text("concrete", uri: uri)])
        }
    }
    await server.addTool(Tool(name: "run")) { _, _ in
        await witness.call()
        return .init(content: [.text("ran")])
    }
    if options.dSkill { await server.serveSkills(from: DynamicSkillCatalog()) }
    return server
}

/// An official MCP server behind `MCPHTTPEndpoint` and Hummingbird on
/// 127.0.0.1 and an OS-chosen port.
func withHTTP(_ witness: Witness, _ options: FixtureOptions = .init(), eras: MCPHTTPEndpoint.ProtocolEras = .all,
              _ body: @Sendable (String, ServerRegistry) async throws -> Void) async throws {
    let registry = ServerRegistry()
    let endpoint = MCPHTTPEndpoint(configuration: .init(originValidator: .localhost(), eras: eras)) {
        let server = try await makeServer(witness, options)
        await registry.add(server)
        return server
    }
    let router = Router(context: MCPRequestContext.self)
    router.addMCPEndpoint(endpoint)
    let (ports, continuation) = AsyncStream<Int>.makeStream()
    var logger = Logger(label: "mcpfs-runtime-tests")
    logger.logLevel = .critical
    let app = Application(responder: router.buildResponder(), server: .mcpHTTP1(),
        configuration: .init(address: .hostname("127.0.0.1", port: 0)),
        services: [MCPEndpointService(endpoint)],
        onServerRunning: { channel in
            continuation.yield(channel.localAddress?.port ?? 0)
            continuation.finish()
        }, logger: logger)
    let group = ServiceGroup(services: [app], gracefulShutdownSignals: [], logger: logger)
    let running = Task { try await group.run() }
    var iterator = ports.makeAsyncIterator()
    guard let port = await iterator.next(), port > 0 else { throw WitnessFailure.socket }
    for _ in 0..<200 {
        if await endpoint.handle(MCP.HTTPRequest(method: "GET")).statusCode != 503 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    do {
        try await body("http://127.0.0.1:\(port)/mcp", registry)
    } catch {
        await group.triggerGracefulShutdown()
        _ = try? await running.value
        throw error
    }
    await group.triggerGracefulShutdown()
    try await running.value
}

enum WitnessFailure: Error { case socket, reply, deadline, missingReceipt }
