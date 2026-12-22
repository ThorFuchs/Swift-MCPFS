// SPDX-License-Identifier: Apache-2.0
import Foundation
import Glibc
import Testing
import AsyncHTTPClient
import MCP
import MCPAsyncHTTPClientTransport
import MCPHTTPEndpoint
import MCPFilesystem
import MCPFilesystemHost
import MCPFilesystemLinux
import MCPFilesystemSDK
@testable import MCPFilesystemRuntime

private actor WatchJournal {
    private var acknowledged = false
    private var changes: [ResourceChange] = []
    func ack() { acknowledged = true }
    func isAcknowledged() -> Bool { acknowledged }
    func append(_ change: ResourceChange) { changes.append(change) }
    func events() -> [ResourceChange] { changes }
}

/// A connected official client over `AsyncHTTPClientTransport`, owning its HTTP client.
private func withClient(_ endpoint: String, _ body: (Client) async throws -> Void) async throws {
    let owner = HTTPClient(eventLoopGroup: HTTPClient.defaultEventLoopGroup,
                           configuration: .init(redirectConfiguration: .disallow))
    let client = Client(name: "mcpfs-tests", version: "1")
    do {
        let url = try #require(URL(string: endpoint))
        try await client.connect(transport: AsyncHTTPClientTransport(endpoint: url, httpClient: owner))
        try await body(client)
    } catch {
        await client.disconnect(); try await owner.shutdown(); throw error
    }
    await client.disconnect()
    try await owner.shutdown()
}

private func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw WitnessFailure.deadline }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Suite(.serialized) struct RuntimeBindingTests {
    /// The real runtime path: official client, HTTP, VFS, Linux view and
    /// FUSE driver, with a real SOCK_SEQPACKET peer standing in for the kernel.
    @Test(arguments: [MCPHTTPEndpoint.ProtocolEras.all, .handshakeOnly], [false, true])
    func httpAndDescriptorPath(eras: MCPHTTPEndpoint.ProtocolEras, p03: Bool) async throws {
        let witness = Witness()
        var options = FixtureOptions(); options.p03 = p03
        try await withHTTP(witness, options, eras: eras) { endpoint, _ in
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
                    let grant = try ConcreteResourceGrant(template: "resource://demo/items/{id}", arguments: ["id": "a b"],
                                                          uri: "resource://demo/items/a%20b")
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

    /// A real catalog subscription over HTTP: the change ends the watch.
    @Test func catalogSubscriptionHTTP() async throws {
        let witness = Witness()
        var options = FixtureOptions(); options.p03 = true
        try await withHTTP(witness, options) { endpoint, registry in
            try await withClient(endpoint) { client in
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
                        } catch ResourceFidelityError.watchEnded {
                            #expect(await journal.events() == [.catalogChanged])
                            #expect(await journal.isAcknowledged())
                        }
                    }
                    group.addTask {
                        try await waitUntil { await journal.isAcknowledged() }
                        try await registry.notify(ResourceListChangedNotification.message())
                    }
                    try await group.waitForAll()
                }
                #expect(await witness.counts() == [0, 0, 0, 0])
            }
        }
    }

    @Test func validatedEnvelopeHTTP() async throws {
        let witness = Witness()
        var options = FixtureOptions(); options.p03 = true
        try await withHTTP(witness, options) { endpoint, _ in
            try await withClient(endpoint) { client in
                let grant = try ConcreteResourceGrant(template: "resource://demo/items/{id}", arguments: ["id": "a b"],
                                                      uri: "resource://demo/items/a%20b")
                let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
                    policy: .init(resources: true, resourceOptions: .init(representation: .validatedEnvelope,
                                                                          concreteResources: [grant])))
                #expect(await witness.counts() == [0, 0, 0, 0])
                let envelope = try JSONDecoder().decode(ReadResource.Result.self,
                    from: try await mount.backend.readResource(uri: "resource://demo/text"))
                try #require(envelope.contents.count == 3)
                #expect(envelope.contents[0].body == .text("first"))
                #expect(envelope.contents[1].body == .blob(Data([0, 255, 42])))
                #expect(envelope.contents[2].body == .text("last"))
                let concrete = try JSONDecoder().decode(ReadResource.Result.self,
                    from: try await mount.backend.readResource(uri: grant.uri))
                #expect(concrete.contents.first?.body == .text("concrete"))
                await #expect(throws: FilesystemError.denied) {
                    try await mount.backend.readResource(uri: "resource://demo/items/ungranted")
                }
                #expect(await witness.counts() == [2, 0, 0, 0])
            }
        }
    }

    /// A read before the acknowledgement never seeds the cache; an update
    /// invalidates it; an open handle keeps its snapshot.
    @Test func cacheSubscriptionHTTP() async throws {
        let witness = Witness(), uri = "resource://demo/text"
        var options = FixtureOptions(); options.dCache = true
        try await withHTTP(witness, options) { endpoint, registry in
            try await withClient(endpoint) { client in
                let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
                    policy: .init(resources: true, resourceOptions: .init(watchURIs: [uri], maximumCacheTTL: .seconds(30))))
                let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical, cache: FilesystemCachePolicy())
                let path = "/demo/resources/resource/demo/text"
                let backend = try #require(mount.backend as? SDKFilesystemBackend), journal = WatchJournal()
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
                    try await waitUntil { await journal.isAcknowledged() }
                    let first = try await fs.open(path), second = try await fs.open(path)
                    #expect(try await fs.read(first, offset: 0, count: 100) == Data("version 2".utf8))
                    #expect(try await fs.read(second, offset: 0, count: 100) == Data("version 2".utf8))
                    #expect(await witness.counts() == [2, 0, 0, 0])
                    try await registry.notify(ResourceUpdatedNotification.message(.init(uri: uri)))
                    try await waitUntil { await !journal.events().isEmpty }
                    #expect(await journal.events() == [.updated(uri)])
                    let fresh = try await fs.open(path)
                    #expect(try await fs.read(fresh, offset: 0, count: 100) == Data("version 3".utf8))
                    #expect(try await fs.read(first, offset: 0, count: 100) == Data("version 2".utf8))
                    #expect(await witness.counts() == [3, 0, 0, 0])
                    try await fs.release(first); try await fs.release(second); try await fs.release(fresh)
                    group.cancelAll(); try await group.waitForAll()
                }
                await fs.shutdown()
            }
        }
    }

    @Test func dynamicSkillsHTTP() async throws {
        let witness = Witness()
        var options = FixtureOptions(); options.dSkill = true
        try await withHTTP(witness, options) { endpoint, _ in
            try await withClient(endpoint) { client in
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
                #expect(try await fs.read(support, offset: 0, count: 4096) == Data([0, 255, 42]))
                try await fs.release(support)
                await #expect(throws: FilesystemError.denied) {
                    try await mount.backend.readResource(uri: "skill://dynamic/SKILL.md")
                }
                await #expect(throws: FilesystemError.denied) {
                    try await mount.backend.readSkill(uri: "skill://dynamic/unlisted.bin")
                }
                #expect(await witness.counts() == [0, 0, 0, 0])
                await fs.shutdown()
            }
        }
    }

    @Test func helperRequiredBeforeCredentialOrHandoff() async throws {
        let plan = try MountPlan.parse(["https://example.test", "/tmp/mcp", "--tools", "--execute-tools",
                                        "--allow-tool", "run", "--bearer-token-env", "TOKEN"])
        await #expect(throws: RuntimeBindingError.toolHelperNotAdmitted) {
            try await LinuxHTTPMountRuntime.runBound(plan: plan,
                credential: { _ in Issue.record("unexpected credential lookup"); return nil }, channel: .testSocket,
                mountOwner: { _ in Issue.record("unexpected handoff"); throw WitnessFailure.socket })
        }
    }

    @Test func privilegedIdentityIsRefused() async throws {
        guard geteuid() == 0 else { return }
        let plan = try MountPlan.parse(["https://example.test", "/tmp/mcp", "--resources"])
        await #expect(throws: RuntimeBindingError.privilegedIdentity) {
            try await LinuxHTTPMountRuntime.run(plan: plan, credential: { _ in nil },
                mountOwner: { _ in throw WitnessFailure.socket })
        }
    }

    @Test func inconsistentResourceOptionsAreRefused() async throws {
        let plan = try MountPlan.parse(["https://example.test", "/tmp/mcp", "--tools"])
        await #expect(throws: RuntimeBindingError.inconsistentPlan) {
            try await LinuxHTTPMountRuntime.runBound(plan: plan, credential: { _ in nil }, channel: .testSocket,
                resourceOptions: ["other": .init(watchCatalogChanges: true)],
                mountOwner: { _ in throw WitnessFailure.socket })
        }
        await #expect(throws: RuntimeBindingError.inconsistentPlan) {
            try await LinuxHTTPMountRuntime.runBound(plan: plan, credential: { _ in nil }, channel: .testSocket,
                resourceOptions: ["default": .init(watchCatalogChanges: true)],
                mountOwner: { _ in throw WitnessFailure.socket })
        }
    }
}
