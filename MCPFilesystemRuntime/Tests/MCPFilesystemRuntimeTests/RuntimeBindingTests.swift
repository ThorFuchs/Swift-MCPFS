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
import MCPFilesystemSDK
import MCPSkills
import MCPSkillsClient
import MCPHTTPClient
import AsyncHTTPClient
@testable import MCPFilesystemRuntime

private func json(_ text: String) throws -> JSON {
    try WireCodec.parse(Array(text.utf8), limits: .balanced).result
}
private enum WitnessFailure: Error { case socket, reply, deadline, missingReceipt }
private actor Witness {
    var reads = 0, calls = 0, handoffs = 0, finalizes = 0
    func read() { reads += 1 }
    func nextReadVersion() -> Int { reads += 1; return reads }
    func call() { calls += 1 }
    func handoff() { handoffs += 1 }
    func finalize() { finalizes += 1 }
    func counts() -> [Int] { [reads, calls, handoffs, finalizes] }
}
private actor WatchJournal {
    private var acknowledged = false
    private var changes: [ResourceChange] = []
    func ack() { acknowledged = true }
    func isAcknowledged() -> Bool { acknowledged }
    func append(_ change: ResourceChange) { changes.append(change) }
    func events() -> [ResourceChange] { changes }
}
private let dSkillMarkdown = "---\nname: dynamic\ndescription: Dynamic fixture\n---\nDynamic data.\n"
private func makeServer(_ witness: Witness, p03: Bool = false, dCache: Bool = false, dSkill: Bool = false) async throws -> Server {
    let resource = ResourceProvider(definition: try json(#"{"uri":"resource://demo/text","name":"text","mimeType":"text/plain"}"#)) { _, _ in
        if dCache {
            let version = await witness.nextReadVersion()
            return try json("{\"resultType\":\"complete\",\"contents\":[{\"uri\":\"resource://demo/text\",\"text\":\"version \(version)\"}]}")
        }
        await witness.read()
        if p03 {
            return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/text","mimeType":"text/plain","text":"first"},{"uri":"resource://demo/binary","mimeType":"application/octet-stream","blob":"AP8q"},{"uri":"resource://demo/text","text":"last"}]}"#)
        }
        return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/text","text":"Hello MCPFS"}]}"#)
    }
    let binary = ResourceProvider(definition: try json(#"{"uri":"resource://demo/binary","name":"binary","mimeType":"application/octet-stream"}"#)) { _, _ in
        await witness.read()
        return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/binary","blob":"AP8q"}]}"#)
    }
    let template = ResourceTemplateProvider(definition: try json(#"{"uriTemplate":"resource://demo/items/{id}","name":"item"}"#),
        matches: { uri, _ in uri.utf8.elementsEqual("resource://demo/items/a%20b".utf8) }) { _, _ in
        await witness.read()
        return try json(#"{"resultType":"complete","contents":[{"uri":"resource://demo/items/a%20b","text":"concrete"}]}"#)
    }
    let tool = ToolRegistration(definition: try json(#"{"name":"run","inputSchema":{"type":"object"}}"#)) { _, _ in
        await witness.call()
        return try json(#"{"resultType":"complete","content":[{"type":"text","text":"ran"}]}"#)
    }
    var skillResources: [ResourceProvider] = [], extensions: [ExtensionRegistration] = []
    if dSkill {
        let catalog = try SkillCatalog([SkillSource(path: "dynamic", files: [
            SkillFile(path: "SKILL.md", text: dSkillMarkdown),
            SkillFile(path: "references/data.bin", contents: [0,255,42])], dynamicManifest: true)],
            configuration: SkillCatalogConfiguration(pageSize: 1))
        skillResources = try catalog.resources(); extensions = [try catalog.registration()]
    }
    return try await Server.make(info: json(#"{"name":"runtime-binding","version":"1"}"#),
        catalog: ServerCatalog(tools: [tool], resources: (p03 ? [resource, binary] : [resource]) + skillResources,
                               templates: p03 ? [template] : [], extensions: extensions,
                               cache: dCache ? CacheHints(ttlMilliseconds: 30_000) : nil,
                               listChanged: p03 ? [.listResources] : [], resourceSubscriptions: dCache),
        cursors: CursorProtector(keys: [.init(identifier: ScalarText("runtime"), material: Data(repeating: 7, count: 32))],
                                 active: ScalarText("runtime"), clock: { 1000 }))
}
private func withHTTP(_ witness: Witness, mode: HTTPTransport.ResponseMode, p03: Bool = false, dCache: Bool = false, dSkill: Bool = false,
                      _ body: @escaping @Sendable (String, Server, VerifiedPrincipal) async throws -> Void) async throws {
    let server = try await makeServer(witness, p03: p03, dCache: dCache, dSkill: dSkill)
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
            try await body("http://127.0.0.1:\(address.port)/mcp", server, principal)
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
private func exercise(_ fd: Int32, witness: Witness, p03: Bool = false) async throws {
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
    if p03 {
        let document = try WireCodec.parse(Array(read.dropFirst(16)), limits: .balanced).result
        #expect(document.objectValue?["format"]?.stringValue == "mcpfs.resource-contents.v1")
        #expect(document.objectValue?["requestedURI"]?.stringValue == "resource://demo/text")
        #expect(document.objectValue?["ttlMs"] == nil && document.objectValue?["cacheScope"] == nil)
        let parts = try #require(document.objectValue?["contents"]?.arrayValue)
        try #require(parts.count == 3)
        #expect(parts.map { $0.objectValue?["uri"]?.stringValue } == ["resource://demo/text", "resource://demo/binary", "resource://demo/text"])
        #expect(parts[0].objectValue?["text"]?.stringValue == "first")
        #expect(parts[0].objectValue?["mimeType"]?.stringValue == "text/plain")
        #expect(parts[1].objectValue?["blob"]?.stringValue == "AP8q")
        #expect(parts[1].objectValue?["mimeType"]?.stringValue == "application/octet-stream")
        #expect(parts[2].objectValue?["text"]?.stringValue == "last")
    } else { #expect(Data(read.dropFirst(16)) == Data("Hello MCPFS".utf8)) }
    id += 1
    _ = try await exchange(fd, opcode: 18, id: id, inode: inode, body: word(handle) + Data(repeating: 0, count: 16)); id += 1
    if p03 {
        // Exact concrete grant: the template expression itself is not a file.
        var concreteInode: UInt64 = 1
        for component in ["resources", "resource", "demo", "items", "a%2520b"] {
            let reply = try await exchange(fd, opcode: 1, id: id, inode: concreteInode, body: Data((component + "\0").utf8))
            concreteInode = try field(UInt64.self, reply, 16); id += 1
        }
        let concrete = try await exchange(fd, opcode: 14, id: id, inode: concreteInode, body: word(Int32(O_RDONLY)) + word(UInt32(0)))
        let h = try field(UInt64.self, concrete, 16); id += 1
        let data = try await exchange(fd, opcode: 15, id: id, inode: concreteInode,
            body: word(h) + word(UInt64(0)) + word(UInt32(4096)) + Data(repeating: 0, count: 20)); id += 1
        let doc = try WireCodec.parse(Array(data.dropFirst(16)), limits: .balanced).result
        #expect(doc.objectValue?["requestedURI"]?.stringValue == "resource://demo/items/a%20b")
        #expect(doc.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue == "concrete")
        _ = try await exchange(fd, opcode: 18, id: id, inode: concreteInode, body: word(h) + Data(repeating: 0, count: 16)); id += 1
    }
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
    #expect(await witness.counts() == [p03 ? 2 : 1, 0, 1, 0])
    _ = try await exchange(fd, opcode: 38, id: id, inode: 0)
}

@Suite(.serialized) struct RuntimeBindingTests {
    @Test(arguments: [HTTPTransport.ResponseMode.json, .sse])
    func actualSDKHTTPAndDescriptorPath(mode: HTTPTransport.ResponseMode) async throws {
        try await runHTTPWitness(mode: mode, p03: false)
    }

    @Test(arguments: [HTTPTransport.ResponseMode.json, .sse])
    func p03MultipartTemplateHTTPAndDescriptorPath(mode: HTTPTransport.ResponseMode) async throws {
        try await runHTTPWitness(mode: mode, p03: true)
    }

    private func runHTTPWitness(mode: HTTPTransport.ResponseMode, p03: Bool) async throws {
        let witness = Witness()
        try await withHTTP(witness, mode: mode, p03: p03) { endpoint, _, _ in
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
                    let grant = try ConcreteResourceGrant(template: "resource://demo/items/{id}", arguments: ["id":"a b"], uri: "resource://demo/items/a%20b")
                    return try await LinuxHTTPMountRuntime.runBound(plan: plan,
                        credential: { _ in Issue.record("unexpected credential lookup"); return nil }, channel: .testSocket,
                        resourceOptions: p03 ? ["default": .init(representation: .orderedContents, concreteResources: [grant])] : [:],
                        mountOwner: { admitted in
                            #expect(admitted.servers.count == 1)
                            #expect(await witness.counts() == [0, 0, 0, 0])
                            await witness.handoff()
                            return LinuxMountHandoff(descriptor: lease, finalize: { await witness.finalize() })
                        })
                }
                group.addTask { try await exercise(peer, witness: witness, p03: p03); return nil }
                var result: MountRunReceipt?
                while let next = try await group.next() { if let next { result = next } }
                guard let result else { throw WitnessFailure.missingReceipt }
                return result
            }
            #expect(receipt.cleanCompletion && receipt.discovered == 1 && receipt.closed == 1)
            #expect(await witness.counts() == [p03 ? 2 : 1, 0, 1, 1])
            #expect(throws: OwnedDescriptorError.alreadyConsumed) { try lease.take() }
        }
    }

    /// Actual typed SSE subscription, not a synthetic notification. The frozen
    /// server advertises resource listChanged; individual resource subscribe
    /// advertisement is a separate SDK prerequisite.
    @Test func p03CatalogSubscriptionHTTP() async throws {
        let witness = Witness()
        try await withHTTP(witness, mode: .sse, p03: true) { endpoint, server, principal in
            let url = try #require(URL(string: endpoint))
            let owner = HTTPClient(configuration: .init(redirectConfiguration: .disallow, proxy: nil))
            do {
                let client = Client(transport: HTTPClientTransport(endpoint: url, client: owner,
                    maximumMessageBytes: 1_048_576, timeout: .seconds(10), headers: { [] }))
                let mount = try await SDKFilesystemBackend.discover(name: "watch", client: client,
                    policy: .init(resources: true, resourceOptions: .init(watchCatalogChanges: true)))
                let backend = try #require(mount.backend as? SDKFilesystemBackend)
                let journal = WatchJournal()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        do {
                            try await backend.monitorResourceChanges(onAcknowledged: { await journal.ack() }) {
                                change in await journal.append(change)
                            }
                            throw WitnessFailure.reply // a monitor cannot complete successfully
                        } catch {
                            try #require(await journal.events() == [.catalogChanged])
                            #expect(await journal.isAcknowledged())
                            if error is WitnessFailure { throw error }
                        }
                    }
                    group.addTask {
                        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                        while !(await journal.isAcknowledged()) {
                            guard ContinuousClock.now < deadline else { throw WitnessFailure.deadline }
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        try await server.publish(.resourcesChanged, audience: .principal(principal))
                    }
                    try await group.waitForAll()
                }
                #expect(await witness.counts() == [0, 0, 0, 0])
            } catch {
                try await owner.shutdown(); throw error
            }
            try await owner.shutdown()
        }
    }

    @Test(arguments: [HTTPTransport.ResponseMode.json, .sse])
    func p03DValidatedEnvelopeHTTP(mode: HTTPTransport.ResponseMode) async throws {
        let witness = Witness()
        try await withHTTP(witness, mode: mode, p03: true) { endpoint, _, _ in
            let owner = HTTPClient(configuration: .init(redirectConfiguration: .disallow, proxy: nil))
            do {
                let client = Client(transport: HTTPClientTransport(endpoint: try #require(URL(string: endpoint)), client: owner))
                let grant = try ConcreteResourceGrant(template: "resource://demo/items/{id}", arguments: ["id":"a b"], uri: "resource://demo/items/a%20b")
                let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
                    policy: .init(resources: true, resourceOptions: .init(representation: .validatedEnvelope, concreteResources: [grant])))
                #expect(await witness.counts() == [0,0,0,0])
                let raw = try WireCodec.parse(Array(await mount.backend.readResource(uri: "resource://demo/text")), limits: .balanced).result
                #expect(raw.objectValue?["resultType"]?.stringValue == "complete")
                #expect(raw.objectValue?["cacheScope"]?.stringValue == "private")
                #expect(try raw.objectValue?["ttlMs"]?.numberValue?.integer(as: Int64.self) == 0)
                let parts = try #require(raw.objectValue?["contents"]?.arrayValue)
                try #require(parts.count == 3)
                #expect(parts[0].objectValue?["text"]?.stringValue == "first")
                #expect(parts[1].objectValue?["blob"]?.stringValue == "AP8q")
                #expect(parts[2].objectValue?["text"]?.stringValue == "last")
                #expect(raw.objectValue?["_meta"] != nil)
                let concrete = try WireCodec.parse(Array(await mount.backend.readResource(uri: grant.uri)), limits: .balanced).result
                #expect(concrete.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue == "concrete")
                await #expect(throws: FilesystemError.denied) { try await mount.backend.readResource(uri: "resource://demo/items/ungranted") }
                #expect(await witness.counts() == [2,0,0,0])
            } catch { try await owner.shutdown(); throw error }
            try await owner.shutdown()
        }
    }

    @Test func p03DCacheSubscriptionHTTP() async throws {
        let witness = Witness(), uri = "resource://demo/text"
        try await withHTTP(witness, mode: .sse, dCache: true) { endpoint, server, principal in
            let owner = HTTPClient(configuration: .init(redirectConfiguration: .disallow, proxy: nil))
            do {
                let client = Client(transport: HTTPClientTransport(endpoint: try #require(URL(string: endpoint)), client: owner, timeout: .seconds(10)))
                let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
                    policy: .init(resources: true, resourceOptions: .init(watchURIs: [uri], maximumCacheTTL: .seconds(30))))
                let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical, cache: FilesystemCachePolicy())
                let path = "/demo/resources/resource/demo/text"
                let backend = try #require(mount.backend as? SDKFilesystemBackend), journal = WatchJournal()
                // A read before ACK must never seed a later cache hit.
                let pre = try await fs.open(path)
                #expect(try await fs.read(pre, offset: 0, count: 100) == Data("version 1".utf8))
                try await fs.release(pre)
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        do {
                            try await backend.monitorResourceChanges(onAcknowledged: { await journal.ack() }) { change in
                                if case .updated(let key) = change { try await fs.invalidate(mount: "demo", uri: key) }
                                else { throw WitnessFailure.reply }
                                await journal.append(change)
                            }
                            throw WitnessFailure.reply
                        } catch { if !Task.isCancelled { throw error } }
                    }
                    defer { group.cancelAll() }
                    let end = ContinuousClock.now.advanced(by: .seconds(5))
                    while !(await journal.isAcknowledged()) {
                        guard ContinuousClock.now < end else { throw WitnessFailure.deadline }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let first = try await fs.open(path), second = try await fs.open(path)
                    #expect(try await fs.read(first, offset: 0, count: 100) == Data("version 2".utf8))
                    #expect(try await fs.read(second, offset: 0, count: 100) == Data("version 2".utf8))
                    #expect(await witness.counts() == [2,0,0,0])
                    try await server.publish(.resourceUpdated(ScalarText(uri)), audience: .principal(principal))
                    let updateEnd = ContinuousClock.now.advanced(by: .seconds(5))
                    while await journal.events().isEmpty {
                        guard ContinuousClock.now < updateEnd else { throw WitnessFailure.deadline }
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    #expect(await journal.events() == [.updated(uri)])
                    let fresh = try await fs.open(path)
                    #expect(try await fs.read(fresh, offset: 0, count: 100) == Data("version 3".utf8))
                    #expect(try await fs.read(first, offset: 0, count: 100) == Data("version 2".utf8))
                    #expect(await witness.counts() == [3,0,0,0])
                    try await fs.release(first); try await fs.release(second); try await fs.release(fresh)
                    group.cancelAll(); try await group.waitForAll()
                }
                await fs.shutdown()
            } catch { try await owner.shutdown(); throw error }
            try await owner.shutdown()
        }
    }

    @Test(arguments: [HTTPTransport.ResponseMode.json, .sse])
    func p03DDynamicSkillsHTTP(mode: HTTPTransport.ResponseMode) async throws {
        let witness = Witness()
        try await withHTTP(witness, mode: mode, dSkill: true) { endpoint, _, _ in
            let owner = HTTPClient(configuration: .init(redirectConfiguration: .disallow, proxy: nil))
            do {
                let client = Client(transport: HTTPClientTransport(endpoint: try #require(URL(string: endpoint)), client: owner))
                let discovered = try await client.discover()
                #expect(SkillsClient.isSupported(by: discovered))
                // The old fixed-only client rejects rather than accepting empty manifests.
                await #expect(throws: ClientError.self) { _ = try await SkillsClient(client: client).list() }
                let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
                    policy: .init(skills: true, resourceOptions: .init(dynamicSkills: true)))
                let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical)
                let root = "/demo/skills/dynamic/SKILL.md", file = "/demo/skills/dynamic/references/data.bin"
                #expect(try await fs.lookup(root).kind == .skill)
                #expect(try await fs.lookup(file).kind == .skill)
                let handle = try await fs.open(root)
                #expect(try await fs.read(handle, offset: 0, count: 4096) == Data(dSkillMarkdown.utf8))
                try await fs.release(handle)
                let support = try await fs.open(file)
                #expect(try await fs.read(support, offset: 0, count: 4096) == Data([0,255,42]))
                try await fs.release(support)
                await #expect(throws: FilesystemError.denied) { try await mount.backend.readResource(uri: "skill://dynamic/SKILL.md") }
                await #expect(throws: FilesystemError.denied) { try await mount.backend.readSkill(uri: "skill://dynamic/unlisted.bin") }
                #expect(await witness.counts() == [0,0,0,0])
                await fs.shutdown()
            } catch { try await owner.shutdown(); throw error }
            try await owner.shutdown()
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
