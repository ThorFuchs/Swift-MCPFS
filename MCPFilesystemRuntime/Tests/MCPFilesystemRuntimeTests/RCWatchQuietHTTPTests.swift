// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
import JSON
import MCPProtocol
import MCPClient
import MCPServer
import MCPHTTP
import MCPHTTPClient
import MCPFilesystem
import MCPFilesystemSDK
import AsyncHTTPClient

// Real SDK TCP/SSE + VFS consumer. W02 policy must be admitted before use as
// qualification. This does not claim a FUSE mount or indefinite peer health.
private let quietURI = "resource://demo/text"
private let quietPath = "/demo/resources/resource/demo/text"
private enum QuietFailure: Error, Sendable { case deadline, badListener, badEvent, unexpectedCompletion }
private func quietJSON(_ text: String) throws -> JSON {
    try WireCodec.parse(Array(text.utf8), limits: .balanced).result
}
private actor QuietJournal {
    private var reads = 0
    private var ack: [ContinuousClock.Instant] = []
    private var changes: [ResourceChange] = []
    private var ended = false
    func nextVersion() -> Int { reads += 1; return reads }
    func recordAck() { ack.append(ContinuousClock.now) }
    func record(_ change: ResourceChange) { changes.append(change) }
    func end() { ended = true }
    func state() -> (reads: Int, ack: [ContinuousClock.Instant], changes: [ResourceChange], ended: Bool) {
        (reads, ack, changes, ended)
    }
    func awaitAck() async throws -> ContinuousClock.Instant {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ack.isEmpty && !ended {
            guard ContinuousClock.now < deadline else { throw QuietFailure.deadline }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard ack.count == 1, !ended, let first = ack.first else { throw QuietFailure.badEvent }
        return first
    }
    func awaitUpdate(before deadline: ContinuousClock.Instant) async throws {
        while changes.isEmpty && !ended {
            guard ContinuousClock.now < deadline else { throw QuietFailure.deadline }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard !ended, changes == [.updated(quietURI)], ContinuousClock.now < deadline else { throw QuietFailure.badEvent }
    }
}
private func quietMonitor(backend: SDKFilesystemBackend, fs: VirtualFilesystem, journal: QuietJournal) async throws {
    do {
        try await backend.monitorResourceChanges(onAcknowledged: { await journal.recordAck() }) { change in
            guard case .updated(let uri) = change, uri.utf8.elementsEqual(quietURI.utf8) else { throw QuietFailure.badEvent }
            try await fs.invalidate(mount: "demo", uri: uri)
            await journal.record(change)
        }
        await journal.end()
        throw QuietFailure.unexpectedCompletion
    } catch ResourceFidelityError.watchEnded { await journal.end() }
    catch { await journal.end(); throw error }
}
private func quietExercise(endpoint: URL, owner: HTTPClient, server: Server, principal: VerifiedPrincipal, journal: QuietJournal) async throws {
    let client = Client(transport: HTTPClientTransport(endpoint: endpoint, client: owner, timeout: .seconds(10)))
    let mount = try await SDKFilesystemBackend.discover(name: "demo", client: client,
        policy: .init(resources: true, resourceOptions: .init(watchURIs: [quietURI], maximumCacheTTL: .seconds(10))))
    let backend = try #require(mount.backend as? SDKFilesystemBackend)
    let fs = try VirtualFilesystem(mounts: [mount], layout: .hierarchical, cache: FilesystemCachePolicy())
    do {
        async let monitor: Void = quietMonitor(backend: backend, fs: fs, journal: journal)
        let ack = try await journal.awaitAck()
        try #require(await server.activity.subscriptions == 1)
        // Fixed quiet interval, measured from actual client ACK, not from listen start.
        try await ContinuousClock().sleep(until: ack.advanced(by: .seconds(30)))
        let afterQuiet = await journal.state()
        try #require(!afterQuiet.ended && afterQuiet.ack.count == 1 && afterQuiet.changes.isEmpty && afterQuiet.reads == 0)
        try #require(await server.activity.subscriptions == 1)
        // Fresh near-update cache proof: the earliest possible expiration is
        // conservatively measured from before the first open, not its completion.
        let beforeOpen = ContinuousClock.now
        let earliestExpiry = beforeOpen.advanced(by: .seconds(10))
        let first = try await fs.open(quietPath), warm = try await fs.open(quietPath)
        try #require(try await fs.read(first, offset: 0, count: 100) == Data("version 1".utf8))
        try #require(try await fs.read(warm, offset: 0, count: 100) == Data("version 1".utf8))
        try #require(await journal.state().reads == 1)
        try #require(ContinuousClock.now < earliestExpiry)
        try await server.publish(.resourceUpdated(ScalarText(quietURI)), audience: .principal(principal))
        try await journal.awaitUpdate(before: min(earliestExpiry, ContinuousClock.now.advanced(by: .seconds(5))))
        let updated = try await fs.open(quietPath)
        try #require(try await fs.read(updated, offset: 0, count: 100) == Data("version 2".utf8))
        try #require(ContinuousClock.now < earliestExpiry)
        #expect(try await fs.read(first, offset: 0, count: 100) == Data("version 1".utf8))
        #expect(await journal.state().reads == 2)
        #expect(await server.activity.subscriptions == 1)
        try await fs.release(first); try await fs.release(warm); try await fs.release(updated)
        await server.closeSubscriptions()
        try await monitor
        let terminal = await journal.state()
        #expect(terminal.ended && terminal.ack.count == 1 && terminal.changes == [.updated(quietURI)] && terminal.reads == 2)
        #expect(await server.activity.subscriptions == 0)
        // The public backend must not start another stream on this authority.
        await #expect(throws: ResourceFidelityError.watchEnded) {
            try await backend.monitorResourceChanges { _ in throw QuietFailure.badEvent }
        }
    } catch { await fs.shutdown(); throw error }
    await fs.shutdown()
}

@Suite(.serialized) struct RCWatchQuietHTTPTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MCPFS_W1_QUIET_APPROVED"] == "1"))
    func quietThirtySecondsThenCausalUpdateAndExplicitCompletion() async throws {
        let journal = QuietJournal()
        let provider = ResourceProvider(definition: try quietJSON(#"{"uri":"resource://demo/text","name":"text","mimeType":"text/plain"}"#)) { _, _ in
            let version = await journal.nextVersion()
            return try quietJSON(#"{"resultType":"complete","contents":[{"uri":"resource://demo/text","text":"version \#(version)"}]}"#)
        }
        let server = try await Server.make(info: quietJSON(#"{"name":"rc-watch-quiet","version":"1"}"#),
            catalog: ServerCatalog(resources: [provider], cache: CacheHints(ttlMilliseconds: 30_000), resourceSubscriptions: true),
            cursors: CursorProtector(keys: [.init(identifier: ScalarText("rc-watch"), material: Data(repeating: 7, count: 32))],
                active: ScalarText("rc-watch"), clock: { 1000 }))
        let principal = VerifiedPrincipal(subject: ScalarText("rc-watch"), issuer: ScalarText("development"),
            resource: ScalarText("loopback"), scopes: [])
        let transport = try HTTPTransport(server: server, configuration: .init(host: "127.0.0.1", port: 0,
            authority: AuthorityPolicy(authorities: ["127.0.0.1"], origins: [], portPolicy: .boundListener),
            security: .loopbackDevelopment(principal), responseMode: .sse, connections: 8,
            ioMilliseconds: 10000, drainMilliseconds: 1000))
        let ready = AsyncStream<HTTPTransport.Address>.makeStream(bufferingPolicy: .bufferingNewest(1))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { ready.continuation.finish() }
                try await transport.run { address in ready.continuation.yield(address) }
            }
            do {
                var iterator = ready.stream.makeAsyncIterator()
                let address = try #require(await iterator.next())
                guard address.host == "127.0.0.1", !address.tls, (1...65535).contains(address.port),
                      let endpoint = URL(string: "http://127.0.0.1:\(address.port)/mcp") else { throw QuietFailure.badListener }
                let owner = HTTPClient(configuration: .init(redirectConfiguration: .disallow, proxy: nil))
                do { try await quietExercise(endpoint: endpoint, owner: owner, server: server, principal: principal, journal: journal) }
                catch { await server.closeSubscriptions(); try await owner.shutdown(); throw error }
                try await owner.shutdown()
            } catch { await transport.shutdown(); group.cancelAll(); throw error }
            await transport.shutdown(); try await group.waitForAll()
        }
        let activity = await transport.activity
        #expect(activity.connections == 0 && activity.requests == 0 && activity.writeTimeouts == 0)
        #expect(await server.activity.subscriptions == 0)
    }
}
