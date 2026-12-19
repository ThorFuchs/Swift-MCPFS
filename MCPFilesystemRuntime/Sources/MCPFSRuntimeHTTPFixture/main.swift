// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import JSON
import MCPProtocol
import MCPServer
import MCPHTTP
import MCPSkills

// Qualification only. No arbitrary endpoint, credentials, or external effects.
private actor Witness {
    var reads = 0, calls = 0
    func read() { reads += 1 }
    func call() { calls += 1 }
    func counts() -> (Int, Int) { (reads, calls) }
}
private enum FixtureError: Error { case arguments, control, listener, counts }
private func json(_ text: String) throws -> JSON { try WireCodec.parse(Array(text.utf8), limits: .balanced).result }
private func emit(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
private func controlEOF() async throws {
    while true {
        try Task.checkCancellation()
        var p = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let n = poll(&p, 1, 0)
        if n < 0 && errno == EINTR { continue }
        guard n >= 0 else { throw FixtureError.control }
        if n == 0 { try await Task.sleep(for: .milliseconds(10)); continue }
        guard p.revents & Int16(POLLIN | POLLHUP) != 0 else { throw FixtureError.control }
        var byte: UInt8 = 0
        let read = Glibc.read(STDIN_FILENO, &byte, 1)
        if read == 0 { return }
        if read < 0 && errno == EINTR { continue }
        throw FixtureError.control
    }
}
private func run() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let mode = args.first, ["json", "sse"].contains(mode),
          args.count == 1 || (args.count == 2 && ["--hold-read", "--p03d-envelope"].contains(args[1])) else { throw FixtureError.arguments }
    let holdRead = args.count == 2 && args[1] == "--hold-read"
    let fidelity = args.count == 2 && args[1] == "--p03d-envelope"
    let witness = Witness()
    let resource = ResourceProvider(definition: try json(#"{"uri":"resource://demo/text","name":"text","mimeType":"text/plain"}"#)) { _, _ in
        await witness.read()
        // Qualification-only barrier: actual SDK provider entered but no
        // response has been returned. The supervisor may terminate only this
        // owned fixture process to witness loss during the outstanding read.
        if holdRead {
            emit("FIXTURE_READ_ENTERED")
            try await Task.sleep(for: .seconds(3600))
        }
        if fidelity {
            return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/text","mimeType":"text/plain","text":"first"},{"uri":"resource://demo/binary","mimeType":"application/octet-stream","blob":"AP8q"},{"uri":"resource://demo/text","text":"last"}]}"#)
        }
        return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/text","text":"Hello MCPFS"}]}"#)
    }
    let tool = ToolRegistration(definition: try json(#"{"name":"run","inputSchema":{"type":"object"}}"#)) { _, _ in
        await witness.call()
        return try json(#"{"resultType":"complete","content":[{"type":"text","text":"ran"}]}"#)
    }
    var resources = [resource], templates: [ResourceTemplateProvider] = [], extensions: [ExtensionRegistration] = []
    if fidelity {
        resources.append(ResourceProvider(definition: try json(#"{"uri":"resource://demo/binary","name":"binary"}"#)) { _, _ in
            await witness.read()
            return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/binary","blob":"AP8q"}]}"#)
        })
        templates.append(ResourceTemplateProvider(definition: try json(#"{"uriTemplate":"resource://demo/items/{id}","name":"item"}"#),
            matches: { uri, _ in uri.utf8.elementsEqual("resource://demo/items/a%20b".utf8) }) { _, _ in
            await witness.read()
            return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/items/a%20b","text":"concrete"}]}"#)
        })
        let skills = try SkillCatalog([SkillSource(path: "dynamic", files: [
            SkillFile(path: "SKILL.md", text: "---\nname: dynamic\ndescription: Dynamic fixture\n---\nDynamic data.\n"),
            SkillFile(path: "references/data.bin", contents: [0,255,42])], dynamicManifest: true)],
            configuration: SkillCatalogConfiguration(pageSize: 1))
        resources += try skills.resources(); extensions = [try skills.registration()]
    }
    let server = try await Server.make(info: json(#"{"name":"runtime-foreground-fixture","version":"1"}"#),
        catalog: ServerCatalog(tools: [tool], resources: resources, templates: templates, extensions: extensions),
        cursors: CursorProtector(keys: [.init(identifier: ScalarText("fixture"), material: Data(repeating: 7, count: 32))],
                                 active: ScalarText("fixture"), clock: { 1000 }))
    let principal = VerifiedPrincipal(subject: ScalarText("fixture"), issuer: ScalarText("development"),
                                      resource: ScalarText("loopback"), scopes: [])
    let transport = try HTTPTransport(server: server, configuration: .init(
        host: "127.0.0.1", port: 0,
        authority: AuthorityPolicy(authorities: ["127.0.0.1"], origins: [], portPolicy: .boundListener),
        security: .loopbackDevelopment(principal), responseMode: args[0] == "json" ? .json : .sse,
        connections: 8, ioMilliseconds: 10000, drainMilliseconds: 1000))
    try await withThrowingTaskGroup(of: Bool.self) { group in
        group.addTask {
            try await transport.run { address in
                guard address.host == "127.0.0.1", !address.tls, (1...65535).contains(address.port) else { throw FixtureError.listener }
                emit("FIXTURE_READY port=\(address.port)")
            }; return false
        }
        group.addTask { try await controlEOF(); return true }
        do {
            guard try await group.next() == true else { throw FixtureError.listener }
            await transport.shutdown()
            guard try await group.next() == false else { throw FixtureError.listener }
        } catch { await transport.shutdown(); group.cancelAll(); throw error }
    }
    let counts = await witness.counts(), activity = await transport.activity
    emit("FIXTURE_JOIN reads=\(counts.0) calls=\(counts.1) connections=\(activity.connections) requests=\(activity.requests)")
    guard counts == (fidelity ? 2 : 1, 0), activity.connections == 0, activity.requests == 0, activity.writeTimeouts == 0 else { throw FixtureError.counts }
}
do { try await run() } catch { FileHandle.standardError.write(Data("FIXTURE_HOLD\n".utf8)); exit(1) }
